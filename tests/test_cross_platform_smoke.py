"""端到端冒烟：在全新的临时 HOME 里，用子进程把采集器的各个入口各跑一遍。

这是 Windows 版的最低保障（CI 在 windows-latest 上跑同一份），要确认：
采集器能启动；账本和缓存能写（含文件锁）；stdout 以 UTF-8 输出中文；
带中文的 config.json 与同步快照读得出来；Windows 风格的工作目录（C:\\…）能归到项目上。
macOS / Linux 同样适用。默认跑源码（python3 -m collector）；
环境变量 TOKEI_SMOKE_COLLECTOR 指向打包好的 .pyz 时改跑打包产物。"""

import datetime as dt
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
PACKED = os.environ.get("TOKEI_SMOKE_COLLECTOR")
if PACKED:
    COMMAND = [sys.executable, str(pathlib.Path(PACKED).resolve())]
else:
    COMMAND = [sys.executable, "-m", "collector"]
WIN_CWD = "C:\\Users\\dev\\演示项目"


def minutes_before(now, minutes):
    """比 now 早 minutes 分钟的时刻；不会早过今天 0 点，免得凌晨跑测试时记录跑到昨天去。
    被钳到 0 点时按秒错开，保证先后顺序不变。"""
    midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
    wanted = now - dt.timedelta(minutes=minutes)
    return max(wanted, midnight + dt.timedelta(seconds=30 - minutes))


CLAUDE_TURNS = (
    # (input, output, cache_read, cache_creation)
    (1200, 300, 40_000, 2_000),
    (800, 150, 42_000, 0),
)


def claude_session(now):
    entries = []
    for n, (tokens_in, tokens_out, cache_read, cache_write) in enumerate(CLAUDE_TURNS):
        when = minutes_before(now, 10 - n).isoformat()
        question = {"role": "user", "content": "帮我看看这个函数 ⚡"}
        entries.append({"type": "user", "timestamp": when, "uuid": "u%d" % n,
                        "parentUuid": None, "cwd": WIN_CWD, "message": question})
        usage = {"input_tokens": tokens_in, "output_tokens": tokens_out,
                 "cache_read_input_tokens": cache_read,
                 "cache_creation_input_tokens": cache_write}
        answer = {"id": "msg-%d" % n, "model": "claude-opus-5-5", "usage": usage}
        entries.append({"type": "assistant", "timestamp": when, "uuid": "a%d" % n,
                        "parentUuid": "u%d" % n, "requestId": "req-%d" % n,
                        "isSidechain": False, "cwd": WIN_CWD, "message": answer})
    return entries


def codex_rollout(now):
    def row(minutes, kind, payload):
        stamp = minutes_before(now, minutes).isoformat()
        return json.dumps({"timestamp": stamp, "type": kind, "payload": payload},
                          ensure_ascii=False)

    def counters(tokens_in, cached, tokens_out, reasoning):
        return {"input_tokens": tokens_in, "cached_input_tokens": cached,
                "output_tokens": tokens_out, "reasoning_output_tokens": reasoning}

    def token_count(total, last):
        info = {"total_token_usage": counters(*total), "last_token_usage": counters(*last)}
        return {"type": "token_count", "info": info}

    meta = {"id": "smoke-session", "cwd": WIN_CWD, "originator": "codex_cli_rs"}
    rows = [
        row(20, "session_meta", meta),
        row(19, "turn_context", {"model": "gpt-6-sol", "cwd": WIN_CWD}),
        row(18, "event_msg", token_count((5000, 4000, 600, 100), (5000, 4000, 600, 100))),
        row(17, "event_msg", token_count((9000, 7000, 900, 150), (4000, 3000, 300, 50))),
    ]
    return rows


class SmokeRunTests(unittest.TestCase):
    @staticmethod
    def _plant_claude_for(home, now):
        target = home / ".claude" / "projects" / "C--Users-dev-demo" / "smoke.jsonl"
        target.parent.mkdir(parents=True)
        body = "".join(json.dumps(item, ensure_ascii=False) + "\n" for item in claude_session(now))
        target.write_text(body, encoding="utf-8")

    @staticmethod
    def _plant_codex_for(home, now):
        year, month, day = now.strftime("%Y %m %d").split()
        target = home / ".codex" / "sessions" / year / month / day / "rollout-smoke.jsonl"
        target.parent.mkdir(parents=True)
        text = "\n".join(codex_rollout(now)) + "\n"
        if os.environ.get("TOKEI_SMOKE_COMPRESSED_CODEX", "") == "1":
            packed = subprocess.check_output(["zstd", "-q", "-c"], input=text.encode("utf-8"),
                                             timeout=10)
            target.with_suffix(".jsonl.zst").write_bytes(packed)
        else:
            target.write_text(text, encoding="utf-8")

    @staticmethod
    def _config_for(home):
        sync_dir = home / "sync"
        sync_dir.mkdir(parents=True)
        data_dir = home / ".tokei"
        data_dir.mkdir()
        config = {"device_id": "smoke-pc", "sync_dir": str(sync_dir),
                  "auto_sync": False, "note": "中文配置", "auto_pricing_enabled": False}
        (data_dir / "config.json").write_text(json.dumps(config, ensure_ascii=False),
                                              encoding="utf-8")
        return sync_dir

    @staticmethod
    def _env_for(home):
        env = dict(os.environ)
        for name in [k for k in env if k.startswith(("TOKEI_", "CODEX_", "CLAUDE_", "GROK_"))]:
            del env[name]
        env["HOME"] = env["USERPROFILE"] = str(home)
        env["APPDATA"] = str(home / "AppData" / "Roaming")
        env["LOCALAPPDATA"] = str(home / "AppData" / "Local")
        # 本机说不定真装着 agy：冒烟测试绝不能去启动真的 agy 跑 /usage。
        env["TOKEI_AGY_BIN"] = str(home / "no-agy-in-tests")
        # 刻意不设 PYTHONIOENCODING / PYTHONUTF8：Windows 上得靠脚本自己把 stdout 切成 UTF-8。
        for name in ("PYTHONIOENCODING", "PYTHONUTF8"):
            env.pop(name, None)
        return env

    @classmethod
    def setUpClass(cls) -> None:  # noqa: D102
        cls._tmp = tempfile.TemporaryDirectory(prefix="smoke-home-")
        cls.addClassCleanup(cls._tmp.cleanup)
        cls.home = pathlib.Path(cls._tmp.name)
        now = dt.datetime.now().astimezone()
        cls._plant_claude_for(cls.home, now)
        cls._plant_codex_for(cls.home, now)
        cls.sync_dir = cls._config_for(cls.home)
        cls.env = cls._env_for(cls.home)

    def run_script(self, *args: str) -> str:
        done = subprocess.run(COMMAND + list(args), env=self.env, cwd=str(ROOT),
                              capture_output=True, timeout=180)
        if done.returncode != 0:
            tail = done.stderr.decode("utf-8", errors="replace")[-3000:]
            self.fail("%s 退出码 %d:\n%s" % (args, done.returncode, tail))
        return done.stdout.decode("utf-8")

    def test_json_run_counts_tokens_and_leaves_snapshot_and_ledger(self):
        for attempt in (1, 2):  # 第二轮会走缓存、账本合并和文件锁
            data = json.loads(self.run_script("--json"))
            today = data["claude"]["ranges"]["today"]
            note = "第 %d 轮" % attempt
            self.assertEqual(2000, today["in"], note)
            self.assertEqual(450, today["out"], note)
            self.assertEqual(82_000, today["cr"], note)
            self.assertEqual(2_000, today["cw"], note)
            self.assertEqual(["Opus 5.5"], [m["name"] for m in today["models"]], note)
            codex = data["codex"]["ranges"]["today"]
            self.assertEqual((2000, 7000, 900), (codex["in"], codex["cached"], codex["out"]), note)
            self.assertEqual(["GPT-6 Sol"], [m["name"] for m in codex["models"]], note)
        snapshot = self.sync_dir.joinpath("smoke-pc.json")
        self.assertTrue(snapshot.exists(), "同步快照没写出来")
        self.assertIsInstance(json.loads(snapshot.read_text(encoding="utf-8")), dict)
        self.assertTrue(self.home.joinpath(".tokei", "ledger.json").exists(), "账本没落盘")

    def test_windows_style_working_directory_becomes_a_project(self):
        listing = self.run_script("--projects")
        self.assertIn("演示项目", listing, "C:\\ 开头的工作目录被当成非绝对路径过滤掉了")

    def test_remaining_entry_points_emit_json(self):
        for flag in ("--dashboard", "--daily-costs", "--wrapped", "--quota-detail"):
            with self.subTest(flag=flag):
                json.loads(self.run_script(flag))
