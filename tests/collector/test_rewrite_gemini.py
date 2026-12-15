"""Gemini CLI / Antigravity 采集：现场构造快照、变更日志和 Antigravity 会话库（protobuf 按 2.36 的描述符编码）。"""

import json
import os
import sqlite3
from datetime import datetime

from collector.tools import gemini
from rewrite_support import CollectorTestCase

DAY = "2026-12-14"


def varint(value):
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        out.append(byte | (0x80 if value else 0))
        if not value:
            return bytes(out)


def field(number, value):
    if isinstance(value, int):
        return varint(number << 3) + varint(value)
    return varint(number << 3 | 2) + varint(len(value)) + value


def generation(model, inp, out, cached, thoughts, epoch=None, reply=None, ttft=None, stream=None):
    usage = field(2, inp) + field(3, out) + field(5, cached) + field(9, thoughts)
    if reply is not None:
        usage += field(10, reply)
    record = field(19, model.encode()) + field(4, usage)
    if epoch is not None:
        record += field(9, field(4, field(1, epoch)))
    if ttft is not None:
        record += field(11, field(1, ttft)) + field(12, field(1, stream))
    return record


def epoch(text):
    return int(datetime.fromisoformat(text).astimezone().timestamp())


def make_database(path, records, steps=(), wake=False):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    connection = sqlite3.connect(path)
    connection.executescript("CREATE TABLE gen_metadata (idx INTEGER, data BLOB);"
                             "CREATE TABLE steps (idx INTEGER, metadata BLOB);"
                             "CREATE TABLE trajectory_metadata_blob (data BLOB);")
    for index, data in enumerate(records):
        connection.execute("INSERT INTO gen_metadata VALUES (?, ?)", (index, data))
    for index, stamp in steps:
        connection.execute("INSERT INTO steps VALUES (?, ?)", (index, field(1, field(1, stamp))))
    marker = b"/Users/demo/Library/tokei-agy-wake" if wake else b"/Users/demo/project"
    connection.execute("INSERT INTO trajectory_metadata_blob VALUES (?)", (field(1, marker),))
    connection.commit()
    connection.close()


def message(mid, stamp, inp, out, cached=0, thoughts=0, model="gemini-3.1-pro", kind="gemini"):
    return {"id": mid, "type": kind, "timestamp": stamp, "model": model,
            "tokens": {"input": inp, "output": out, "cached": cached, "thoughts": thoughts}}


class GeminiTests(CollectorTestCase):
    def scan(self, cache=None):
        return gemini.scan(self.book, self.ranges, cache_dir=cache or self.cache)

    def chats(self, *parts):
        return self.path(".gemini", "tmp", "proj-hash", "chats", *parts)

    def write_json(self, path, value):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as handle:
            json.dump(value, handle)

    def write_lines(self, path, rows):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as handle:
            for row in rows:
                handle.write((row if isinstance(row, str) else json.dumps(row)) + "\n")

    def test_snapshot_messages_and_cost(self):
        self.write_json(self.chats("session-a.json"), {"sessionId": "s-a", "lastUpdated": "2026-12-14T03:00:00Z",
            "messages": [message("u1", "2026-12-14T02:00:00Z", 999, 999, kind="user"),
                         message("g1", "2026-12-14T02:00:05Z", 10000, 500, cached=4000, thoughts=200),
                         {"id": "g2", "type": "gemini", "timestamp": "2026-12-14T02:01:00Z"}]})
        result = self.scan()
        day = result["days"][DAY]
        self.assertEqual((day["in"], day["out"], day["cached"], day["thoughts"]), (10000, 500, 4000, 200))
        self.assertAlmostEqual(day["cost"], gemini.event_cost(self.book, "gemini-3.1-pro", 10000, 500, 4000, 200))
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["cached"], total["sessions"]), (6000, 4000, 1))
        self.assertAlmostEqual(total["hit"], 40.0)

    def test_change_log_replay_wins_over_snapshot(self):
        self.write_json(self.chats("session-b.json"), {"sessionId": "s-b", "lastUpdated": "2026-12-14T09:00:00Z",
            "messages": [message("g1", "2026-12-14T02:00:00Z", 100, 10)]})
        self.write_lines(self.chats("session-b.jsonl"), [
            {"sessionId": "s-b", "messages": [message("g1", "2026-12-14T02:00:00Z", 100, 10)]},
            message("g2", "2026-12-14T02:01:00Z", 200, 20),
            message("g3", "2026-12-14T02:02:00Z", 300, 30),
            {"$rewindTo": "g3"},                                   # 回退：g3 及之后作废
            {"$push": {"messages": [message("g4", "2026-12-14T02:03:00Z", 400, 40)]}},
            {"$set": {"lastUpdated": "2026-12-14T02:04:00Z"}},
            "not json",
        ])
        day = self.scan()["days"][DAY]
        # 变更日志（rank 2）比快照（rank 1）完整，取它：g1 + g2 + g4
        self.assertEqual((day["in"], day["out"]), (700, 70))
        self.assertEqual(day["sessions"], ["s-b"])

    def test_subagent_change_logs_under_chats_count(self):
        self.write_lines(self.chats("parent-id", "child.jsonl"), [
            {"sessionId": "child"}, message("c1", "2026-12-14T05:00:00Z", 50, 5)])
        self.write_lines(self.path(".gemini", "tmp", "proj-hash", "logs.jsonl"), [
            message("x1", "2026-12-14T05:00:00Z", 99999, 99999)])    # 不在 chats 下，不读
        self.assertEqual(self.scan()["days"][DAY]["in"], 50)

    def test_antigravity_database(self):
        db = self.path(".gemini", "antigravity", "conversations", "conv-1.db")
        stamp = epoch("2026-12-14T10:00:00+08:00")
        make_database(db, [
            field(1, generation("gemini-3.1-pro", 8000, 900, 2000, 300, epoch=stamp, reply=600, ttft=2, stream=6)),
            # 没写时间：借引用步骤（字段 2）的时间
            field(2, varint(7)) + field(1, generation("gemini-3.1-pro", 1000, 100, 0, 0)),
            # 时间不可信、数字离谱：丢掉
            field(1, generation("gemini-3.1-pro", 10, 10, 0, 0, epoch=5)),
            field(1, generation("gemini-3.1-pro", 200_000_000, 1, 0, 0, epoch=stamp)),
        ], steps=[(7, stamp + 60)])
        make_database(self.path(".gemini", "antigravity", "conversations", "wake.db"),
                      [field(1, generation("gemini-3.1-pro", 5000, 5000, 0, 0, epoch=stamp))], wake=True)
        result = self.scan()
        day = result["days"][DAY]
        # 输入记 输入 + 缓存；输出取回复字段 600（不是含思考的 900）
        self.assertEqual((day["in"], day["out"], day["cached"], day["thoughts"]), (8000 + 2000 + 1000, 700, 2000, 300))
        self.assertEqual(day["sessions"], ["conv-1"])
        self.assertEqual(day["perf"]["gemini-3.1-pro"]["n"], 1)

    def test_database_beats_change_log_for_same_session(self):
        stamp = epoch("2026-12-14T10:00:00+08:00")
        make_database(self.path(".gemini", "antigravity", "conversations", "same.db"),
                      [field(1, generation("gemini-3.1-pro", 100, 10, 0, 0, epoch=stamp))])
        self.write_lines(self.chats("same.jsonl"), [{"sessionId": "same", "lastUpdated": "2099-01-01T00:00:00Z"},
                                                    message("g1", "2026-12-14T02:00:00Z", 5000, 500)])
        self.assertEqual(self.scan()["days"][DAY]["in"], 100)

    def test_corrupt_snapshot_only_skips_that_file(self):
        os.makedirs(self.chats(), exist_ok=True)
        with open(self.chats("session-bad.json"), "w") as handle:
            handle.write("{broken")
        self.write_json(self.chats("session-ok.json"), {"sessionId": "ok",
            "messages": [message("g1", "2026-12-14T02:00:00Z", 100, 10)]})
        self.assertEqual(self.scan()["days"][DAY]["in"], 100)

    def test_learned_directory_and_cache(self):
        learned = self.path("elsewhere", "conversations")
        self.write_json(self.path(".tokei", "antigravity_dirs.json"), {"dirs": [learned, "relative/ignored"]})
        stamp = epoch("2026-12-14T10:00:00+08:00")
        make_database(os.path.join(learned, "c.db"), [field(1, generation("gemini-3.1-pro", 300, 30, 0, 0, epoch=stamp))])
        cold = self.scan()
        self.assertEqual(cold["days"][DAY]["in"], 300)
        self.assertEqual(self.scan(), cold)

    def test_protobuf_decoder_stops_at_garbage(self):
        good = field(1, 5) + field(2, b"ab")
        self.assertEqual(gemini.fields(good + b"\xff\xff\xff"), [(1, 0, 5), (2, 2, b"ab")])
        self.assertEqual(gemini.fields("not bytes"), [])

    def test_unreadable_changed_file_keeps_last_result(self):
        snapshot = self.chats("session-k.json")
        self.write_json(snapshot, {"sessionId": "k", "messages": [message("g1", "2026-12-14T02:00:00Z", 100, 10)]})
        self.assertEqual(self.scan()["days"][DAY]["in"], 100)
        with open(snapshot, "w") as handle:     # 正在被改写，这一刻读到半截
            handle.write('{"sessionId": "k", "mess')
        self.assertEqual(self.scan()["days"][DAY]["in"], 100)
