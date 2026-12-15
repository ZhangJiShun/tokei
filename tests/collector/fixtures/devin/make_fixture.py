"""生成 Devin CLI 的脱敏样本库 home/.local/share/devin/cli/sessions.db（内容、路径、ID 全是虚构的）。

python3 tests/collector/fixtures/devin/make_fixture.py   # 重新生成后连同 .db 一起提交

覆盖：兄弟节点重复写的同一次回复（只算一次）、消息没带时刻用行时间（按节点区分，不合并）、
推理档位后缀（claude-opus-5-5-high、gpt-5.5-high）、模型取自会话表、没有模型（记 devin）、
认不得价格的模型、数字写成字符串、二进制消息体、坏 JSON / 非对象 / 没有 metrics / 全 0 / 时间坏掉的行、
首字延迟与总耗时。另在 ~/Library/Application Support/devin/cli/ 放一份不该被读的库（只取第一个存在的库）。
"""

import json
import os
import sqlite3
from datetime import datetime, timedelta, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
TZ = timezone(timedelta(hours=8))


def at(day, hour, minute=0, second=0, micro=0):
    return datetime(2026, 12, day, hour, minute, second, micro, tzinfo=TZ) if isinstance(day, int) else \
        datetime(*day, hour, minute, second, micro, tzinfo=TZ)


def iso(moment):
    return moment.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def assistant(created=None, model=None, inp=0, out=0, cr=0, cw=None, ttft=None, total=None):
    metadata = {"metrics": {"input_tokens": inp, "output_tokens": out, "cache_read_tokens": cr,
                            "cache_creation_tokens": cw}}
    if created is not None:
        metadata["created_at"] = created
    if model is not None:
        metadata["generation_model"] = model
    if ttft is not None:
        metadata["metrics"]["ttft_ms"] = ttft
        metadata["metrics"]["total_time_ms"] = total
    return json.dumps({"role": "assistant", "content": [{"type": "text", "text": "（示例回复）"}],
                       "metadata": metadata})


def build(path, sessions, nodes):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    if os.path.exists(path):
        os.remove(path)
    db = sqlite3.connect(path)
    db.executescript("""
        CREATE TABLE sessions (id TEXT PRIMARY KEY, title TEXT, model TEXT, working_directory TEXT,
                               created_at INTEGER, last_activity_at INTEGER);
        CREATE TABLE message_nodes (row_id INTEGER PRIMARY KEY, node_id TEXT NOT NULL, session_id TEXT NOT NULL,
                                    parent_node_id TEXT, chat_message BLOB, created_at INTEGER);
        CREATE INDEX idx_message_nodes_session ON message_nodes(session_id, created_at);
    """)
    db.executemany("INSERT INTO sessions VALUES (?, ?, ?, ?, ?, ?)", sessions)
    db.executemany("INSERT INTO message_nodes (node_id, session_id, parent_node_id, chat_message, created_at) "
                   "VALUES (?, ?, ?, ?, ?)", nodes)
    db.commit()
    db.execute("VACUUM")
    db.close()


def main():
    t = lambda moment: int(moment.timestamp())
    s1, s2, s3, s4 = "dv-sess-0001", "dv-sess-0002", "dv-sess-0003", "dv-sess-0004"
    sessions = [
        (s1, "示例会话一", "claude-opus-5-5-high", "/work/demo-a", t(at(15, 9)), t(at(15, 11))),
        (s2, "示例会话二", "gpt-5.5-high", "/work/demo-b", t(at(14, 8)), t(at(14, 9))),
        (s3, "示例会话三", None, "/work/demo-c", t(at(8, 10)), t(at(8, 10))),
        (s4, "示例会话四", "  ", None, t(at((2026, 11, 20), 16)), t(at((2026, 11, 20), 17))),
    ]
    user = json.dumps({"role": "user", "content": [{"type": "text", "text": "（示例提问）"}], "metadata": {}})
    reply_a = at(15, 9, 30, 12, 345678)
    nodes = [
        # 会话一（今天）：同一次回复写进两个兄弟节点，只算一次；带首字延迟和总耗时
        ("n-0001", s1, None, user, t(at(15, 9, 30))),
        ("n-0002", s1, "n-0001", assistant(iso(reply_a), "claude-opus-5-5-high", 11486, 254, 6450, None, 900, 5900),
         t(reply_a)),
        ("n-0003", s1, "n-0001", assistant(iso(reply_a), "claude-opus-5-5-high", 11486, 254, 6450, None, 900, 5900),
         t(reply_a)),
        # 同一会话另一次回复：生成模型写在消息里，带缓存写；数字是字符串
        ("n-0004", s1, "n-0002", assistant(iso(at(15, 10, 5, 1, 7)), "claude-sonnet-5-5", "2400", "380", "15000",
                                           "1200", 700, 4200), t(at(15, 10, 5, 1))),
        # 消息没带时刻：用行时间、按节点区分，两个兄弟节点都算
        ("n-0005", s1, "n-0004", assistant(None, "claude-sonnet-5-5", 500, 60, 0, 0), t(at(15, 10, 40))),
        ("n-0006", s1, "n-0004", assistant(None, "claude-sonnet-5-5", 500, 60, 0, 0), t(at(15, 10, 40))),
        # 二进制消息体
        ("n-0007", s1, "n-0006", assistant(iso(at(15, 11)), "claude-opus-5-5-high", 900, 120, 3000, 0).encode(),
         t(at(15, 11))),
        # 坏行：坏 JSON、不是对象、没有 metrics、全 0、两个时间都坏、无法解码的二进制
        ("n-0008", s1, None, "{坏掉的 JSON", t(at(15, 11, 1))),
        ("n-0009", s1, None, "[1, 2, 3]", t(at(15, 11, 2))),
        ("n-0010", s1, None, user, t(at(15, 11, 3))),
        ("n-0011", s1, None, assistant(iso(at(15, 11, 4)), "claude-opus-5-5-high", 0, 0, 0, None), t(at(15, 11, 4))),
        ("n-0012", s1, None, assistant("不是时间", "claude-opus-5-5-high", 10, 10, 0, 0), None),
        ("n-0013", s1, None, b"\xff\xfe\x00bad", t(at(15, 11, 5))),
        # 会话二（昨天，本周一）：消息不写模型，取会话表的 gpt-5.5-high（按 GPT-5.5 计价，档位 high）
        ("n-0101", s2, None, assistant(iso(at(14, 8, 15)), None, 30000, 1500, 120000, 0, 1200, 21200),
         t(at(14, 8, 15))),
        ("n-0102", s2, "n-0101", assistant(iso(at(14, 8, 40)), None, 8000, 600, 40000, 0), t(at(14, 8, 40))),
        # 认不得价格的模型：保留原名，成本 0
        ("n-0103", s2, "n-0102", assistant(iso(at(14, 8, 50)), "swe-1.6", 7000, 900, 0, 0, 300, 9300),
         t(at(14, 8, 50))),
        # 会话三（上周）：哪里都没有模型 → 记在 devin 这一行；时刻是毫秒数字
        ("n-0201", s3, None, assistant(int(at(8, 10, 20).timestamp() * 1000), None, 4000, 300, 0, 0),
         t(at(8, 10, 20))),
        # 会话四（上个月）：会话表的模型是空白；消息里有模型
        ("n-0301", s4, None, assistant(iso(at((2026, 11, 20), 16, 30)), "claude-opus-5-5", 2000, 100, 5000, 800),
         t(at((2026, 11, 20), 16, 30))),
    ]
    build(os.path.join(HERE, "home", ".local", "share", "devin", "cli", "sessions.db"), sessions, nodes)
    # 第二个候选位置的库不该被读：前一个存在就只读前一个
    build(os.path.join(HERE, "home", "Library", "Application Support", "devin", "cli", "sessions.db"),
          [("dv-ignored", "不该读到", "claude-opus-5-5", None, 0, 0)],
          [("n-x", "dv-ignored", None, assistant(iso(at(15, 12)), "claude-opus-5-5", 99999, 99999, 0, 0),
            t(at(15, 12)))])


if __name__ == "__main__":
    main()
