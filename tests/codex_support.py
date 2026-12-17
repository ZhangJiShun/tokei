"""Codex 老测试改写后共用的构造工具：拼 rollout 记录、写进临时 HOME、调新采集器 codex.scan。

tests/collector/ 里的公共部分（临时 HOME、固定时区）靠 sys.path 引入；全量测试里 test_collector_rewrite.py
也会调整同一份路径，这里先放好，单独跑某个文件时也能用。
"""

import json
import os
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from rewrite_support import CollectorTestCase, write_lines  # noqa: E402
from collector.tools import codex  # noqa: E402

FOUR = ("input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens")


def read_json(path):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


def write_json(path, payload):
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(payload, handle)


def line(record):
    return (json.dumps(record) + "\n").encode()


def session_meta(sid, parent=None, history_base=None, cwd="/tmp/project"):
    payload = {"session_id": parent or sid, "id": sid, "cwd": cwd, "model_provider": "custom"}
    if parent:
        payload["forked_from_id"] = parent
    if history_base is not None:
        payload["history_mode"] = "paginated"
        payload["history_base"] = history_base
    return line({"timestamp": "2024-01-08T00:00:00Z", "type": "session_meta", "payload": payload})


def turn_context(ts, model, ordinal=None):
    record = {"timestamp": ts}
    if ordinal is not None:
        record["ordinal"] = ordinal
    record.update({"type": "turn_context", "payload": {"model": model, "cwd": "/tmp/project"}})
    return line(record)


def token_count(ts, total, last, ordinal=None, rate_limits=None):
    record = {"timestamp": ts}
    if ordinal is not None:
        record["ordinal"] = ordinal
    info = {"total_token_usage": dict(zip(FOUR, total)), "last_token_usage": dict(zip(FOUR, last))}
    record.update({"type": "event_msg", "payload": {"type": "token_count", "info": info}})
    if rate_limits is not None:
        record["payload"]["rate_limits"] = rate_limits
    return line(record)


def usage_record(ts, response_id, usage, thread_total=None, thread_id=None):
    """新式 token_usage_record：本次四数、可带累计四数和所属线程。"""
    payload = {"response_id": response_id, "usage": dict(zip(FOUR, usage))}
    if thread_total is not None:
        payload["thread_token_usage"] = dict(zip(FOUR, thread_total))
    if thread_id:
        payload["thread_id"] = thread_id
    return line({"timestamp": ts, "type": "token_usage_record", "payload": payload})


def event(ts, day, total, last, model="gpt-5.4", rid=None, reserved=False):
    """采集器内部的事件列表：时间, 本地日期, 累计四数, 本次四数, 模型原名, 响应 ID 指纹, 生成秒数, 首字延迟, 是否 Reserve。"""
    return [ts, day, *total, *last, model, rid, None, None, reserved]


def entry(sid, events, parent=None, page=None, rids=(), size=1):
    return {"sid": sid, "parent": parent, "page": page, "size": size, "events": events,
            "state": {"rids": sorted(rids)}}


class CodexTestCase(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.n = 0

    def put(self, name, *lines, archived=False):
        base = os.path.join(self.home, ".codex", "archived_sessions" if archived else "sessions")
        path = os.path.join(base, name)
        write_lines(path, list(lines))
        return path

    def scan(self):
        return codex.scan(self.book, self.ranges, cache_dir=self.cache)

    def total(self):
        return self.scan()["ranges"]["all"]

    @staticmethod
    def rows(bucket):
        return {row["model_id"]: row for row in bucket["models"]}


class FakeCtx:
    """额度模块碰外界的替身：固定时间，按网址片段应答，记下所有请求。"""

    def __init__(self, now=1_785_000_000.0, env=None, local_only=False):
        from collector.quotas.context import Response
        self._response = Response
        self.env = dict(env or {})
        self.tools = {}
        self.local_only = local_only
        self.now_value = now
        self.routes = []     # [(网址片段, 状态码, JSON 或 None)]
        self.calls = []      # [(网址, headers)]

    def now(self):
        return self.now_value

    def route(self, fragment, payload=None, status=200):
        self.routes.append((fragment, status, payload))

    def script(self, fragment, *steps):
        """按顺序应答：每步是 JSON 内容、(状态码, 内容) 或一个异常；用完后重复最后一步。"""
        self.routes.append((fragment, "script", list(steps)))

    def request(self, url, *, method="GET", headers=None, body=None, timeout=5, max_bytes=1 << 20, **_):
        self.calls.append((url, dict(headers or {})))
        for fragment, status, payload in self.routes:
            if fragment in url and status == "script":
                step = payload.pop(0) if len(payload) > 1 else payload[0]
                if isinstance(step, Exception):
                    raise step
                code, content = step if isinstance(step, tuple) else (200, step)
                return self._response(code, {}, json.dumps(content).encode())
            if fragment in url:
                return self._response(status, {}, json.dumps(payload).encode() if payload is not None else b"")
        raise OSError("offline")


TOKEN_AUTH = {"tokens": {"access_token": "test-token", "account_id": "test-account"}}


class QuotaTestCase(CodexTestCase):
    """临时 HOME 下的 ~/.codex 与 ~/.tokei。"""

    def codex_file(self, name, payload=None, text=None):
        path = os.path.join(self.home, ".codex", name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text if text is not None else json.dumps(payload))
        return path

    def state(self, name):
        from collector.core import paths
        return os.path.join(paths.user_dir(), name)

    def write_state(self, name, payload):
        from collector.core import paths
        os.makedirs(paths.user_dir(), exist_ok=True)
        write_json(self.state(name), payload)

    def read_state(self, name):
        return read_json(self.state(name))

    def cred(self, account_id="test-account"):
        from collector.quotas import codex as quota
        return quota.credentials({"tokens": {"access_token": "test-token", "account_id": account_id}})


# ---------------------------------------------------------------- Claude 日志构造

from datetime import date, datetime, timedelta  # noqa: E402

from collector.core import ledger as ledger_module  # noqa: E402
from collector.tools import claude  # noqa: E402


def compact(record):
    return json.dumps(record, separators=(",", ":"))


def at(moment):
    return moment.isoformat()


def claude_user(uuid, when, text="hi"):
    """键序和紧凑格式与真实日志一致，采集器才会把它认作续读的切点。"""
    return compact({"parentUuid": None, "isSidechain": False, "type": "user",
                    "message": {"role": "user", "content": text}, "uuid": uuid, "timestamp": at(when)})


def claude_assistant(message_id, when, model="claude-opus-5-5", inp=0, out=0, cr=0, cw=0, searches=0, cw5=None,
                     cw1=None, fetches=0, request_id="auto", event_id=None, sidechain=False):
    usage = {"input_tokens": inp, "output_tokens": out, "cache_read_input_tokens": cr,
             "cache_creation_input_tokens": cw}
    if searches or fetches:
        usage["server_tool_use"] = {"web_search_requests": searches, "web_fetch_requests": fetches}
    if cw5 is not None or cw1 is not None:
        usage["cache_creation"] = {"ephemeral_5m_input_tokens": cw5, "ephemeral_1h_input_tokens": cw1}
    return compact({"parentUuid": None, "isSidechain": sidechain, "type": "assistant", "timestamp": at(when),
                    "uuid": event_id, "requestId": ("req-" + str(message_id)) if request_id == "auto" else request_id,
                    "cwd": "/tmp/claude-project",
                    "message": {"id": message_id, "model": model, "usage": usage}})


def cost_state(session_id, models, start_time=0):
    usage = {}
    for model, u in models.items():
        usage[model] = {"inputTokens": u.get("in", 0), "outputTokens": u.get("out", 0),
                        "cacheReadInputTokens": u.get("cr", 0), "cacheCreationInputTokens": u.get("cw", 0),
                        "webSearchRequests": u.get("ws", 0), "costUSD": u.get("cost_usd", 0)}
        if "cw1" in u:
            usage[model]["cacheCreationEphemeral5mInputTokens"] = u.get("cw5", 0)
            usage[model]["cacheCreationEphemeral1hInputTokens"] = u["cw1"]
    return compact({"type": "cost-state", "sessionId": session_id, "totalCostUSD": 0, "totalAPIDuration": 0,
                    "totalAPIDurationWithoutRetries": 0, "totalToolDuration": 0, "totalLinesAdded": 0,
                    "totalLinesRemoved": 0, "totalDuration": 0, "startTime": start_time, "modelUsage": usage,
                    "hasUnknownModelCost": False})


class ClaudeTestCase(CollectorTestCase):
    """~/.claude/projects 下写日志，用 claude.scan 扫；"今天"是固定的 2026-12-15。"""

    def setUp(self):
        super().setUp()
        self.now = datetime(2026, 12, 15, 10, 0).astimezone()
        self.ledger_path = os.path.join(self.work, "ledger.json")
        self.ledger = None

    def write(self, name, lines, append=False):
        path = os.path.join(self.claude_root(), name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "a" if append else "w", encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")
        return path

    def scan_all(self):
        return claude.scan(self.book, self.ranges, cache_dir=self.cache, root=self.claude_root())

    def scan(self, key="all"):
        return self.scan_all()["ranges"][key]

    @staticmethod
    def models(bucket):
        return {row["name"]: row for row in bucket["models"]}

    def cache_entry(self, path):
        return read_json(os.path.join(self.cache, "claude.json"))["files"][path]

    def use_ledger(self, reload=False):
        self.ledger = ledger_module.Ledger(self.ledger_path, today=date(2026, 12, 15)).open()
        ledger_module.activate(self.ledger)
        if not reload:
            self.addCleanup(ledger_module.deactivate)
        return self.ledger
