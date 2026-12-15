"""生成 Muse Code 的脱敏样本 home/.local/share/muse/sessions/**/session.jsonl（内容、路径、ID 全是虚构的）。

python3 tests/collector/fixtures/musecode/make_fixture.py   # 重新生成后连同 .jsonl 一起提交

覆盖：两种会话目录层级（sessions/<年>/<月>/<日>/<会话>/ 与 sessions/<会话>/）；同一 source_run_record_id
重复写（只算一次）；模型「同主模型」时取 run.model.configured 配的模型；事件自带模型；没有模型（不进模型行）；
cached_tokens / cache_read_tokens 两种写法、缓存读大于输入时截到输入；秒 / 毫秒 / 微秒时间戳、ISO 时间（跳过）；
坏 JSON、全 0、不是 model_completed 的事件；没有 stream.id 的会话（会话 ID 用文件路径）；不在两种层级里的文件。
"""

import json
import os
from datetime import datetime, timedelta, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "home", ".local", "share", "muse", "sessions")
TZ = timezone(timedelta(hours=8))


def epoch(day, hour, minute=0):
    month, day = (12, day) if isinstance(day, int) else day
    return datetime(2026, month, day, hour, minute, tzinfo=TZ).timestamp()


def line(record):
    return json.dumps(record, ensure_ascii=False) + "\n"


def meta(stream_id, workspace):
    return {"stream": {"id": stream_id, "kind": "session"}, "payload_type": "runtime.session.metadata",
            "payload": {"record": {"workspace_root": workspace, "title": "（示例会话）"}}}


def configured(stream_id, run_id, model):
    return {"stream": {"id": stream_id}, "payload_type": "run.model.configured",
            "payload": {"record": {"run_stream": {"id": run_id}, "model_id": model}}}


def completed(stream_id, record_id, run_id, recorded_at, usage, model="same-as-main", duration=None):
    event = {"kind": "model_completed", "model": model, "usage": usage}
    if duration is not None:
        event["duration_ms"] = duration
    record = {"payload_type": "runtime.session", "recorded_at": recorded_at,
              "payload": {"kind": "run", "run_id": run_id, "event": event}}
    if stream_id:
        record["stream"] = {"id": stream_id}
    if record_id:
        record["source_run_record_id"] = record_id
    return record


def write(path, records, tail=""):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.writelines(line(r) for r in records)
        handle.write(tail)


def main():
    a = "muse-sess-a"
    write(os.path.join(ROOT, "2026", "12", "15", a, "session.jsonl"), [
        meta(a, "/work/demo-muse"),
        configured(a, "run-a1", "muse-spark"),
        configured(a, "run-a2", "same-as-main"),
        # 毫秒时间戳；同一记录写了两遍
        completed(a, "rec-a1", "run-a1", int(epoch(15, 9) * 1000),
                  {"input_tokens": 12000, "cached_tokens": 8000, "output_tokens": 900, "reasoning_tokens": 300},
                  duration=6000),
        completed(a, "rec-a1", "run-a1", int(epoch(15, 9) * 1000),
                  {"input_tokens": 12000, "cached_tokens": 8000, "output_tokens": 900, "reasoning_tokens": 300},
                  duration=6000),
        # 事件自带模型；缓存读用另一种写法、带缓存写；微秒时间戳
        completed(a, "rec-a2", "run-a2", int(epoch(15, 9, 30) * 1_000_000),
                  {"input_tokens": 5000, "cache_read_tokens": 3000, "output_tokens": 400, "cache_write_tokens": 700},
                  model="claude-sonnet-5-5", duration=4000),
        # 不是 model_completed 的事件、全 0、ISO 时间（跳过）
        {"stream": {"id": a}, "payload_type": "runtime.session", "recorded_at": epoch(15, 9, 40),
         "payload": {"kind": "run", "run_id": "run-a1", "event": {"kind": "model_started", "model": "muse-spark"}}},
        completed(a, "rec-a3", "run-a1", epoch(15, 9, 41), {"input_tokens": 0, "output_tokens": 0}),
        completed(a, "rec-a4", "run-a1", "2026-12-15T01:42:00Z", {"input_tokens": 50, "output_tokens": 5}),
        # 没有记录 ID：照算；缓存读大于输入，截到输入
        completed(a, None, "run-a1", epoch(15, 10), {"input_tokens": 400, "cached_tokens": 900, "output_tokens": 60}),
    ], tail="{坏掉的一行 model_completed\n")

    b = "muse-sess-b"
    write(os.path.join(ROOT, b, "session.jsonl"), [
        meta(b, "/work/demo-muse-b"),
        configured(b, "run-b1", "muse-spark"),
        # 秒时间戳（昨天）
        completed(b, "rec-b1", "run-b1", epoch(14, 20), {"input_tokens": 30000, "cached_tokens": 24000,
                                                         "output_tokens": 2100, "reasoning_tokens": 800},
                  duration=21000),
        # 运行没配模型 → 没有模型（只进合计、按 unknown 查不到价，成本 0）
        completed(b, "rec-b2", "run-b9", epoch(8, 11), {"input_tokens": 700, "output_tokens": 90}),
        # 上个月
        completed(b, "rec-b3", "run-b1", epoch((11, 22), 15), {"input_tokens": 9000, "cached_tokens": 6000,
                                                               "output_tokens": 500}),
    ])

    # 没有 stream.id：会话 ID 用文件路径
    write(os.path.join(ROOT, "2026", "12", "02", "muse-sess-c", "session.jsonl"), [
        {"payload_type": "run.model.configured",
         "payload": {"record": {"run_stream": {"id": "run-c1"}, "model_id": "muse-spark"}}},
        completed(None, "rec-c1", "run-c1", epoch(2, 14), {"input_tokens": 2500, "cached_tokens": 1000,
                                                           "output_tokens": 300}),
    ])
    # 不在两种层级里的文件不读
    write(os.path.join(ROOT, "2026", "12", "misplaced", "session.jsonl"), [
        completed("muse-x", "rec-x", "run-x", epoch(15, 12), {"input_tokens": 99999, "output_tokens": 99999},
                  model="muse-spark"),
    ])


if __name__ == "__main__":
    main()
