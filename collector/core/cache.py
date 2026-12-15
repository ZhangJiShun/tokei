"""增量缓存：每个工具一份 JSON，记下每个日志文件解析到哪、解析出了什么。

缓存只为省时间，结果必须与不用缓存时一致：格式版本或解析规则版本变了就整份作废，
形状不对的条目丢掉重新解析。写入先写临时文件再改名，进程中途被杀也不会留下半份文件。
"""

import json
import os
import tempfile
import time

from . import paths

FORMAT_VERSION = 1
# 比这更旧的临时文件是写到一半被杀掉的进程留下的
_STALE_TEMP_SECONDS = 3600


class ToolCache:
    def __init__(self, tool, rules_version, directory=None, valid_entry=None):
        self.tool = tool
        self.rules_version = rules_version
        self.directory = directory or paths.cache_dir()
        self.path = os.path.join(self.directory, f"{tool}.json")
        self.valid_entry = valid_entry
        self.files = {}
        self.dirty = False

    def load(self):
        try:
            with open(self.path, "r", encoding="utf-8") as handle:
                payload = json.load(handle)
        except (OSError, ValueError):
            return self
        if (isinstance(payload, dict) and payload.get("format") == FORMAT_VERSION
                and payload.get("rules") == self.rules_version
                and isinstance(payload.get("files"), dict)):
            files = payload["files"]
            check = self.valid_entry
            # 手改过、或结构变了却没升规则版本的条目丢掉重新解析，不让坏缓存一直报错
            self.files = {path: entry for path, entry in files.items()
                          if isinstance(entry, dict) and (check is None or check(entry))}
            self.dirty = len(self.files) != len(files)
        return self

    def put(self, path, entry):
        self.files[path] = entry
        self.dirty = True

    def keep_only(self, live_paths):
        """日志已经不在的文件从缓存里删掉。"""
        for path in [p for p in self.files if p not in live_paths]:
            del self.files[path]
            self.dirty = True

    def save(self):
        if not self.dirty:
            return
        os.makedirs(self.directory, exist_ok=True)
        self._remove_stale_temps()
        payload = {"format": FORMAT_VERSION, "rules": self.rules_version, "files": self.files}
        fd, temp = tempfile.mkstemp(prefix=f".{self.tool}.", suffix=".tmp", dir=self.directory)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                json.dump(payload, handle, ensure_ascii=False, separators=(",", ":"))
            os.replace(temp, self.path)
        except BaseException:
            try:
                os.unlink(temp)
            except OSError:
                pass
            raise
        self.dirty = False

    def _remove_stale_temps(self):
        prefix, cutoff = f".{self.tool}.", time.time() - _STALE_TEMP_SECONDS
        try:
            names = os.listdir(self.directory)
        except OSError:
            return
        for name in names:
            if name.startswith(prefix) and name.endswith(".tmp"):
                path = os.path.join(self.directory, name)
                try:
                    if os.stat(path).st_mtime < cutoff:
                        os.unlink(path)
                except OSError:
                    pass
