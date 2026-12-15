"""生成 MiniMax Code 的脱敏样本：home/.minimax/v2/sqlite/runtime-state.sqlite 和
home/.minimax/v2/observability/logs/*.log（内容、路径、ID 全是虚构的）。

python3 tests/collector/fixtures/minimax/make_fixture.py   # 重新生成后连同 .sqlite、.log 一起提交

覆盖：库里 model 列为空、模型来自日志（两份日志）；model 列有值；同会话其余轮次兜底；哪里都没有模型
（记 minimax）；推理 token 与 raw.totalTokens 对得上才计；全 0 / 时间缺失的行；计时的四种配对
（单次调用、同桶两次调用按时间窗口、旧回复没存桶用落盘时刻、只有请求总耗时）；日志里的坏 JSON、
缺模型、没写完的半行（不该被读）、库里没有的轮次（挂起）、不是 .log 的文件。
"""

import json
import os
import sqlite3
from datetime import datetime, timedelta, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "home", ".minimax", "v2")
TZ = timezone(timedelta(hours=8))


def ms(day, hour, minute=0, second=0):
    month, day = (12, day) if isinstance(day, int) else day
    return int(datetime(2026, month, day, hour, minute, second, tzinfo=TZ).timestamp() * 1000)


def raw(total):
    return json.dumps({"totalTokens": total, "provider": "minimax"})


def reply(usage=None, tool_calls=None):
    data = {"role": "assistant", "content": "（示例回复）"}
    if usage is not None:
        data["usage"] = usage
    if tool_calls:
        data["tool_calls"] = tool_calls
    return json.dumps(data)


def main():
    path = os.path.join(ROOT, "sqlite", "runtime-state.sqlite")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    if os.path.exists(path):
        os.remove(path)
    db = sqlite3.connect(path)
    db.executescript("""
        CREATE TABLE local_runtime_sessions (session_id TEXT PRIMARY KEY, workspace_dir TEXT,
                                             is_default_workspace INTEGER);
        CREATE TABLE local_runtime_token_usage (id INTEGER PRIMARY KEY, session_id TEXT, turn_id TEXT, model TEXT,
            ts INTEGER, input_tokens INTEGER, output_tokens INTEGER, reasoning_tokens INTEGER,
            cache_read_tokens INTEGER, cache_write_tokens INTEGER, cost_usd REAL, raw TEXT);
        CREATE TABLE local_runtime_message_rows (id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, turn_id TEXT,
            created_at_ms INTEGER, data_json TEXT);
    """)
    db.executemany("INSERT INTO local_runtime_sessions VALUES (?, ?, ?)", [
        ("mm-s1", "/work/demo-mm", 0), ("mm-s2", "/work/demo-mm2", 0), ("mm-s3", "/work/.scratch", 1)])
    usage = [
        # id, 会话, 轮次, 模型, 时刻, 输入, 输出, 推理, 缓存读, 缓存写, raw
        (1, "mm-s1", "t1", None, ms(15, 10, 0), 3000, 400, 0, 20000, 500, raw(23900)),
        (2, "mm-s1", "t2", None, ms(15, 10, 10), 1000, 200, 0, 5000, 0, raw(6200)),
        (3, "mm-s1", "t2", None, ms(15, 10, 10, 30), 1000, 200, 0, 5000, 0, raw(6200)),
        (4, "mm-s1", "t3", "", ms(15, 10, 20), 1500, 300, 0, 8000, 0, raw(9800)),
        (5, "mm-s1", "t4", "MiniMax-M2.5", ms(15, 10, 30), 2000, 500, 150, 9000, 0, raw(11650)),
        (6, "mm-s1", "t5", None, ms(15, 10, 40), 1200, 260, 80, 6000, 0, raw(9999)),
        (7, "mm-s1", "t5", None, ms(15, 10, 41), 0, 0, 0, 0, 0, raw(0)),
        (8, "mm-s1", "t5", None, None, 100, 100, 0, 0, 0, raw(200)),
        (9, "mm-s2", None, None, ms(14, 9, 0), 4000, 600, 0, 0, 0, None),
        (10, "mm-s2", "t6", None, ms(14, 9, 5), 2500, 420, 0, 12000, 300, raw(15220)),
        (11, "mm-s3", "t7", None, ms(3, 9, 15), 5000, 800, 0, 30000, 1000, raw(36800)),
        (12, "mm-s3", "t9", None, ms(3, 9, 25), 600, 90, 0, 2000, 0, raw(2690)),
        (13, "mm-s2", "t6", None, ms((11, 28), 18, 0), 700, 50, 0, 0, 0, raw(750)),
    ]
    db.executemany("INSERT INTO local_runtime_token_usage VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?)", usage)
    buckets = lambda i, o, cr, cw, **timing: dict({"input_tokens": i, "output_tokens": o, "cache_read": cr,
                                                   "cache_write": cw}, **timing)
    messages = [
        ("mm-s1", "user", "t1", ms(15, 9, 59, 58), json.dumps({"role": "user", "content": "（示例提问）"})),
        # 单次调用：解码 4 秒、请求 5.2 秒 → 首字 1.2 秒
        ("mm-s1", "assistant", "t1", ms(15, 10, 0, 6),
         reply(buckets(3000, 400, 20000, 500, decode_duration_ms=4000, request_duration_ms=5200))),
        # 同桶两次调用：按各自的请求时间窗口配对
        ("mm-s1", "assistant", "t2", ms(15, 10, 10, 20), reply(buckets(1000, 200, 5000, 0, decode_duration_ms=3000))),
        ("mm-s1", "assistant", "t2", ms(15, 10, 10, 50), reply(buckets(1000, 200, 5000, 0, decode_duration_ms=3500))),
        # 旧回复没存桶：一轮一次调用、没调工具 → 用落盘时刻推算（含首字等待）
        ("mm-s1", "assistant", "t3", ms(15, 10, 20, 8), reply()),
        ("mm-s1", "assistant", "t4", ms(15, 10, 30, 9), reply(buckets(2000, 500, 9000, 0, decode_duration_ms=6000,
                                                                     request_duration_ms=7000))),
        # 调过工具、只有请求总耗时
        ("mm-s2", "assistant", "t6", ms(14, 9, 5, 12), reply(buckets(2500, 420, 12000, 300, request_duration_ms=9000),
                                                             tool_calls=[{"id": "call-1"}])),
        ("mm-s2", "assistant", "t6", ms(14, 9, 5, 30), "{坏掉的 JSON"),
        ("mm-s3", "assistant", "t7", ms(3, 9, 15, 20), reply(buckets(5000, 800, 30000, 1000, decode_duration_ms=8000))),
    ]
    db.executemany("INSERT INTO local_runtime_message_rows (session_id, role, turn_id, created_at_ms, data_json) "
                   "VALUES (?, ?, ?, ?, ?)", messages)
    db.commit()
    db.execute("VACUUM")
    db.close()

    logs = os.path.join(ROOT, "observability", "logs")
    os.makedirs(logs, exist_ok=True)
    ident = lambda stamp, payload: (f"{stamp} INFO agent.llm llm_response_identifiers "
                                    f"{json.dumps(payload, separators=(',', ':'))}\n")
    with open(os.path.join(logs, "2026-12-15T10.log"), "w", encoding="utf-8") as handle:
        handle.write("2026-12-15T10:00:00.100+08:00 INFO agent.runtime turn started {\"turn_id\":\"t1\"}\n")
        handle.write(ident("2026-12-15T10:00:06.200+08:00", {"session_id": "mm-s1", "turn_id": "t1",
                                                              "model": "MiniMax-M3", "request_id": "req-0001"}))
        handle.write(ident("2026-12-15T10:10:20.200+08:00", {"session_id": "mm-s1", "turn_id": "t2",
                                                              "model": "MiniMax-M3"}))
        handle.write(ident("2026-12-15T10:20:08.200+08:00", {"session_id": "mm-s1", "turn_id": "t3",
                                                              "model": " MiniMax-M2.5 "}))
        handle.write("2026-12-15T10:21:00.000+08:00 WARN agent.llm llm_response_identifiers {坏掉的 JSON\n")
        handle.write(ident("2026-12-15T10:40:00.000+08:00", {"session_id": "mm-s1", "turn_id": "t5", "model": ""}))
        handle.write(ident("2026-12-15T11:00:00.000+08:00", {"session_id": "mm-s9", "turn_id": "t99",
                                                              "model": "MiniMax-M3"}))
    with open(os.path.join(logs, "2026-12-03T09.log"), "w", encoding="utf-8") as handle:
        handle.write(ident("2026-12-03T09:15:20.000+08:00", {"session_id": "mm-s3", "turn_id": "t7",
                                                              "model": "MiniMax-M2.5"}))
        # 没写完的半行：下次读到换行才算
        handle.write('2026-12-03T09:25:01.000+08:00 INFO agent.llm llm_response_identifiers {"turn_id":"t9","mod')
    with open(os.path.join(logs, "notes.txt"), "w", encoding="utf-8") as handle:
        handle.write(ident("2026-12-15T10:30:00.000+08:00", {"turn_id": "t4", "model": "MiniMax-M3"}))


if __name__ == "__main__":
    main()
