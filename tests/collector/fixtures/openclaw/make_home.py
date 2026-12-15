"""生成 OpenClaw 脱敏样本 home/.openclaw（内容、路径、ID 全是虚构的）。

    python3 tests/collector/fixtures/openclaw/make_home.py

要 Python 3.14+（标准库 compression.zstd 造压缩事件）。覆盖情况见 docs/collector-spec/openclaw.md。
"""

import json
import os
import shutil
import sqlite3
from datetime import datetime, timedelta, timezone

from compression import zstd

HERE = os.path.dirname(os.path.abspath(__file__))
STATE = os.path.join(HERE, "home", ".openclaw")
CST = timezone(timedelta(hours=8))


def at(day, hour, minute=0, second=0):
    return datetime(2026, int(day[:2]), int(day[3:]), hour, minute, second, tzinfo=CST)


def iso(moment):
    return moment.astimezone(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def ms(moment):
    return int(moment.timestamp() * 1000)


def assistant(event_id, when, usage, started=None, cost=None, **message):
    """一条助手消息事件；started 是开始请求的时刻（毫秒写进 message.timestamp）。"""
    usage = dict(usage)
    if cost is not None:
        usage["cost"] = cost
    body = {"role": "assistant", "content": [{"type": "text", "text": "好的。"}], "usage": usage, **message}
    if started is not None:
        body["timestamp"] = ms(started)
    event = {"type": "message", "message": body}
    if event_id:
        event["id"] = event_id
    if when is not None:
        event["timestamp"] = iso(when)
    return event


def tokens(inp, out, cr=0, cw=0, reason=0):
    return {"input": inp, "output": out, "cacheRead": cr, "cacheWrite": cw, "reasoningTokens": reason,
            "totalTokens": inp + out + cr + cw}


def text(event):
    return json.dumps(event, ensure_ascii=False, separators=(",", ":"))


def packed(event, indent=1):
    return zstd.compress(json.dumps(event, ensure_ascii=False, indent=indent).encode("utf-8"))


def database(path, script, rows=()):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    connection = sqlite3.connect(path)
    connection.executescript(script)
    for sql, values in rows:
        connection.execute(sql, values)
    connection.commit()
    connection.execute("VACUUM")
    connection.close()


def write_jsonl(path, lines):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write("".join(line + "\n" for line in lines))


def main():
    shutil.rmtree(STATE, ignore_errors=True)

    # ---- 任务库：12-15 两个完成、一个失败、一个进行中、一个状态为空；12-14 成功 + ERROR；12-08 success；created_at=0 不算
    tasks = [("t1", "completed", at("12-15", 9)), ("t2", "Completed", at("12-15", 10)),
             ("t3", "failed", at("12-15", 11)), ("t4", "running", at("12-15", 12)), ("t5", None, at("12-15", 13)),
             ("t6", "succeeded", at("12-14", 9)), ("t7", "ERROR", at("12-14", 10)),
             ("t8", "success", at("12-08", 9))]
    database(os.path.join(STATE, "tasks", "runs.sqlite"),
             "CREATE TABLE task_runs (task_id TEXT PRIMARY KEY, status TEXT, created_at INTEGER);",
             [("INSERT INTO task_runs VALUES (?, ?, ?)", (tid, status, ms(when))) for tid, status, when in tasks]
             + [("INSERT INTO task_runs VALUES (?, ?, ?)", ("t0", "completed", 0))])

    # ---- 全局库：代理库登记表（相对路径、~ 路径、重复、不存在、坏库、空白）
    registry = ["agents/main/agent.sqlite", "~/.openclaw/agents/coder/agent.sqlite", "agents/main/./agent.sqlite",
                "agents/ghost/agent.sqlite", "agents/broken/agent.sqlite", "   "]
    database(os.path.join(STATE, "state", "openclaw.sqlite"),
             "CREATE TABLE agent_databases (agent_id TEXT, path TEXT);",
             [("INSERT INTO agent_databases VALUES (?, ?)", (f"a{i}", p)) for i, p in enumerate(registry)])

    # ---- 主代理库：event_json / event_zstd 两种正文
    duplicate_free = assistant(None, at("12-15", 15, 0, 9), tokens(300, 90, 1000),
                               started=at("12-15", 15), model="claude-sonnet-5.5", cost={"total": 0.004})
    packed_free = assistant(None, at("12-14", 16, 0, 4), tokens(220, 60), model="gpt-5.5",
                            cost={"total": 0.002})
    s1 = [
        ({"type": "message", "id": "u1", "timestamp": iso(at("12-15", 10)),
          "message": {"role": "user", "content": "看一下测试"}}, None),
        # 带 id，日志成本 0.05，端到端 5 秒
        (assistant("e1", at("12-15", 10, 0, 5), tokens(1200, 300, 5000, 400, 50), started=at("12-15", 10),
                   cost={"total": 0.05, "input": 0.01}, model="claude-sonnet-5.5", provider="anthropic"), None),
        # 同一个 e1 又以压缩正文存了一遍：按 id 去重
        (None, assistant("e1", at("12-15", 10, 0, 5), tokens(1200, 300, 5000, 400, 50),
                         cost={"total": 0.05}, model="claude-sonnet-5.5")),
        # 压缩正文、没有事件时间（用 created_at=12-14），日志没成本：按 GPT-5.5 的价估
        (None, assistant("e2", None, tokens(2000, 500, 8000), responseModel="gpt-5.5", model="group/fast")),
        # 没有 id 的文本正文，原文完全相同的第二行去掉
        (duplicate_free, None), (duplicate_free, None),
        # 没有 id 的压缩正文：两份压缩字节不同、内容相同，按规范化 JSON 去重
        (None, packed_free), (None, json.loads(json.dumps(packed_free))),
        # total 为 0 时用分项之和
        (assistant("e3", at("12-15", 17), tokens(100, 40), model="gpt-5.5",
                   cost={"total": 0, "input": 0.001, "output": 0.0015}), None),
        # 消息里没有模型名：用会话窗口的模型（DeepSeek V4 Pro），没成本按价估
        (assistant("e4", at("12-15", 18), tokens(5000, 800, 20000)), None),
        # 价格表里没有的模型、没成本：记 0
        (assistant("e5", at("12-15", 19), tokens(700, 70), model="mystery-model-x"), None),
    ]
    rows = []
    for seq, (plain, compressed) in enumerate(s1, 1):
        created = ms(at("12-14", 20, seq) if compressed is not None and "timestamp" not in compressed
                     else at("12-15", 10, seq))
        blob = packed(compressed, indent=seq % 3) if compressed else None
        rows.append(("s-main-1", seq, text(plain) if plain else None, blob, created))
    # 坏正文：截断的压缩块、不是 JSON 的文本、两列都空
    rows.append(("s-main-1", 20, None, packed(assistant("bad", at("12-15", 20), tokens(9999, 9999)))[:-4],
                 ms(at("12-15", 20))))
    rows.append(("s-main-1", 21, "{不是 JSON", None, ms(at("12-15", 20))))
    rows.append(("s-main-1", 22, None, None, ms(at("12-15", 20))))
    # s-shared：库里这份比 JSONL 那份少，取 JSONL
    rows.append(("s-shared", 1, text(assistant("sh1", at("12-10", 9), tokens(100, 20), model="gpt-5.5",
                                               cost={"total": 0.0007})), None, ms(at("12-10", 9))))
    database(os.path.join(STATE, "agents", "main", "agent.sqlite"),
             "CREATE TABLE transcript_events (id INTEGER PRIMARY KEY, session_id TEXT NOT NULL, seq INTEGER NOT NULL,"
             " event_json TEXT, event_zstd BLOB, created_at INTEGER NOT NULL);"
             "CREATE TABLE session_windows (session_id TEXT PRIMARY KEY, model TEXT);",
             [("INSERT INTO transcript_events (session_id, seq, event_json, event_zstd, created_at)"
               " VALUES (?, ?, ?, ?, ?)", row) for row in rows]
             + [("INSERT INTO session_windows VALUES (?, ?)", ("s-main-1", "deepseek-v4-pro"))])

    # ---- 编码代理库：老结构，只有 event_json
    tie = assistant("tie1", at("12-12", 14, 0, 20), tokens(400, 120, 600), started=at("12-12", 14),
                    model="claude-haiku-5.5", cost={"total": 0.0011})
    coder = [("s-coder", 1, text(assistant("c1", at("12-02", 11), tokens(3000, 400, 12000, 1000),
                                           model="anthropic/claude-opus-5.5", cost={"total": 0.12})), ms(at("12-02", 11))),
             ("s-coder", 2, text(assistant("c2", at("11-20", 11), tokens(900, 100),
                                           model="anthropic/claude-opus-5.5", cost=0.03)), ms(at("11-20", 11))),
             ("s-tie", 1, text(tie), ms(at("12-12", 14)))]
    database(os.path.join(STATE, "agents", "coder", "agent.sqlite"),
             "CREATE TABLE transcript_events (session_id TEXT, seq INTEGER, event_json TEXT, created_at INTEGER);",
             [("INSERT INTO transcript_events VALUES (?, ?, ?, ?)", row) for row in coder])

    # ---- 坏库：没有 transcript_events，整库跳过
    database(os.path.join(STATE, "agents", "broken", "agent.sqlite"), "CREATE TABLE something_else (x INTEGER);")

    # ---- 旧版 JSONL
    shared = [text({"type": "session", "version": 3, "id": "s-shared", "timestamp": iso(at("12-10", 8))}),
              text(assistant("sh1", at("12-10", 9), tokens(100, 20), model="gpt-5.5", cost={"total": 0.0007})),
              text(assistant("sh2", at("12-10", 10), tokens(800, 150, 3000), model="gpt-5.5",
                             cost={"total": 0.003})),
              text(assistant("sh2", at("12-10", 10), tokens(800, 150, 3000), model="gpt-5.5",
                             cost={"total": 0.003})),
              '{"type":"message","usage":',
              text({"type": "message", "id": "u9", "message": {"role": "user", "content": "继续"}})]
    write_jsonl(os.path.join(STATE, "agents", "main", "sessions", "s-shared-file.jsonl"), shared)
    # 没有 session 行：会话 ID 用文件名；坏行跳过
    write_jsonl(os.path.join(STATE, "agents", "main", "sessions", "legacy-a.jsonl"), [
        '{"type": "message", "usage": [',
        text(assistant(None, at("10-01", 9), tokens(500, 50), model="x-ai/grok-4.6", cost={"total": 0.001})),
        text(assistant(None, None, tokens(500, 50), started=at("12-13", 9), model="x-ai/grok-4.6")),
    ])
    # 与编码代理库里 s-tie 完全相同：一样多时取库里那份（结果相同）
    write_jsonl(os.path.join(STATE, "agents", "coder", "sessions", "tie.jsonl"),
                [text({"type": "session", "id": "s-tie"}), text(tie)])
    # 轨迹日志不读
    write_jsonl(os.path.join(STATE, "agents", "main", "sessions", "s-main-1.trajectory.jsonl"),
                [text(assistant("tr1", at("12-15", 9), tokens(99999, 99999), model="gpt-5.5"))])


if __name__ == "__main__":
    main()
