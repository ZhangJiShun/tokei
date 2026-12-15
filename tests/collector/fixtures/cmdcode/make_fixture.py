"""生成 Command Code 的脱敏样本 home/.commandcode/projects/<项目>/<会话>.jsonl（内容、路径、ID 全是虚构的）。

python3 tests/collector/fixtures/cmdcode/make_fixture.py   # 重新生成后连同 .jsonl 一起提交

覆盖：两个项目目录；会话记录给的模型、model_change 换模型、消息自带模型；usage 在顶层或 message 里；
同一消息在文件内重复、在另一个转录（续接的会话）里重复（跨文件只算一次）；没有消息 ID 的按时刻+usage+模型认；
只有成本没有 token；不带时区的时间按 UTC；坏 JSON、用户消息、全 0、时间坏掉、带类型的非消息记录；
hooks-audit-* 和名字带点的副本文件（不读）。
"""

import json
import os

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "home", ".commandcode", "projects")


def line(record):
    return json.dumps(record, ensure_ascii=False) + "\n"


def usage(inp, out, cr=0, cw=0, cost=0.0):
    return {"inputTokens": inp, "outputTokens": out, "cacheReadTokens": cr, "cacheWriteTokens": cw, "costUsd": cost}


def assistant(message_id, timestamp, used, nested=False, model=None, session=None):
    record = {"type": "message", "timestamp": timestamp,
              "message": {"role": "assistant", "content": [{"type": "text", "text": "（示例回复）"}]}}
    if message_id:
        record["id"] = message_id
    if session:
        record["sessionId"] = session
    if model:
        record["model"] = model
    if nested:
        record["message"]["usage"] = used
    else:
        record["usage"] = used
    return record


def write(path, records, tail=""):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.writelines(line(r) for r in records)
        handle.write(tail)


def main():
    demo = os.path.join(ROOT, "-work-demo-cc")
    s1 = [
        {"type": "session", "id": "cc-sess-1", "cwd": "/work/demo-cc", "model": "claude-sonnet-5-5",
         "timestamp": "2026-12-15T01:00:00.000Z"},
        {"type": "message", "id": "u-1", "timestamp": "2026-12-15T01:00:01.000Z",
         "message": {"role": "user", "content": "（示例提问）"}},
        assistant("m-1", "2026-12-15T01:00:09.000Z", usage(3000, 450, 18000, 1200, 0.0213)),
        assistant("m-1", "2026-12-15T01:00:09.000Z", usage(3000, 450, 18000, 1200, 0.0213)),
        {"type": "model_change", "model": "gpt-5.5", "timestamp": "2026-12-15T01:05:00.000Z"},
        assistant("m-2", "2026-12-15T01:06:00.000Z", usage(1800, 300, 9000), nested=True),
        # 没有消息 ID：同一时刻、同一 usage、同一模型的重复只算一次
        assistant(None, "2026-12-15T01:07:00.000Z", usage(500, 40, 0, 0, 0.0011)),
        assistant(None, "2026-12-15T01:07:00.000Z", usage(500, 40, 0, 0, 0.0011)),
        # 只有成本
        assistant("m-3", "2026-12-15T01:08:00.000Z", usage(0, 0, 0, 0, 0.0005)),
        # 消息自带模型；时间不带时区（按 UTC，本地 12-14 23:30）
        assistant("m-4", "2026-12-14T15:30:00", usage(2200, 260, 0, 0, 0.004), model="claude-opus-5-5"),
        # 全 0、时间坏掉、成本是坏值、带类型的非消息记录
        assistant("m-5", "2026-12-15T01:09:00.000Z", usage(0, 0)),
        assistant("m-6", "不是时间", usage(100, 10)),
        assistant("m-7", "2026-12-15T01:10:00.000Z", {"inputTokens": "70", "outputTokens": True, "costUsd": "abc"}),
        {"type": "tool_result", "role": "assistant", "id": "m-8", "timestamp": "2026-12-15T01:11:00.000Z",
         "usage": usage(9999, 9999)},
    ]
    write(os.path.join(demo, "cc-sess-1.jsonl"), s1, tail="{坏掉的一行 \"assistant\"\n")
    # 续接的会话：开头重放了 m-1，跨文件只算一次；会话 ID 从消息上取
    write(os.path.join(demo, "cc-sess-2.jsonl"), [
        assistant("m-1", "2026-12-15T01:00:09.000Z", usage(3000, 450, 18000, 1200, 0.0213), session="cc-sess-2"),
        {"type": "model_change", "model": "claude-sonnet-5-5"},
        assistant("m-9", "2026-12-09T03:00:00.000Z", usage(6000, 700, 30000, 0, 0.0420), session="cc-sess-2"),
    ])
    # 副本和钩子审计日志不读
    write(os.path.join(demo, "cc-sess-1.backup.jsonl"), s1)
    write(os.path.join(demo, "hooks-audit-2026-12-15.jsonl"), [
        assistant("h-1", "2026-12-15T02:00:00.000Z", usage(88888, 8888, 0, 0, 8.8))])
    # 第二个项目：没有会话记录、消息上也没有会话 ID → 会话 ID 用文件路径；没有模型
    write(os.path.join(ROOT, "-work-other-cc", "cc-sess-3.jsonl"), [
        assistant("m-10", "2026-11-25T08:00:00.000Z", usage(1200, 90, 0, 0, 0.0030)),
        assistant("m-11", "2026-12-01T08:00:00+08:00", usage(800, 70, 2000, 0, 0.0020), nested=True),
    ])


if __name__ == "__main__":
    main()
