"""Prime Agent 采集（新采集器 collector.tools.prime_agent）：根会话与嵌套子会话、会话目录覆盖、账本留存和回顾页。"""

import json, os, shutil, sys, unittest
from datetime import date
import unittest.mock as mock
_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.commands import wrapped  # noqa: E402
from collector.commands.inputs import Inputs  # noqa: E402
from collector.core import ledger  # noqa: E402
from collector.tools import prime_agent  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

NOW = "2026-12-15T08:00:00+08:00"
class PrimeAgentUsageTests(CollectorTestCase):
    def write_jsonl_session(self, path, session_id, project, messages):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        header = {"type": "session", "version": 3, "id": session_id, "cwd": project,
                  "timestamp": "2026-08-06T09:00:00Z"}
        records = [header, *messages]
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("\n".join(json.dumps(record) for record in records) + "\n")
    def assistant_message(self, timestamp, model="gpt-5.6-sol", stop_reason="stop", **usage):
        counters = {"input": usage.get("input", 0), "output": usage.get("output", 0),
                    "cacheRead": usage.get("cache_read", 0), "cacheWrite": usage.get("cache_write", 0),
                    "cost": usage.get("cost", {})}
        body = {"role": "assistant", "provider": "metarouter", "model": model,
                "stopReason": stop_reason, "usage": counters}
        return {"type": "message", "timestamp": timestamp, "message": body}

    def scan(self):
        return prime_agent.scan(self.book, self.ranges, cache_dir=self.cache)

    def agent_dir(self):
        return self.path(".prime", "agent")
    def test_nested_child_sessions_count_once_even_when_the_parent_also_attributes_them(self):
        agent = self.agent_dir()
        root_message = self.assistant_message(NOW, input=100, output=20, cache_read=30, cache_write=4, cost={"total": 0.42})
        root_message["id"] = "root-assistant"
        attributed = {"type": "child_usage_attributed", "timestamp": NOW, "targetId": "root-assistant",
                      "childUsage": {"input": 50, "output": 10, "cacheRead": 5, "cacheWrite": 1,
                                     "cost": {"total": 0.2}}}
        self.write_jsonl_session(os.path.join(agent, "sessions", "root.jsonl"), "root", "/tmp/root-project",
                           [root_message, attributed])
        self.write_jsonl_session(os.path.join(agent, "sessions", "root-copy.jsonl"), "root", "/tmp/root-project",
                           [root_message, attributed])
        self.write_jsonl_session(os.path.join(agent, "session-artifacts", "root", "sub-a", "child.jsonl"),
                           "child", "/tmp/child-project",
                           [self.assistant_message(NOW, input=50, output=10, cache_read=5, cache_write=1,
                                           cost={"input": 0.1, "output": 0.1})])
        self.write_jsonl_session(os.path.join(agent, "session-artifacts", "root", "sub-a", "session-artifacts", "child",
                                        "sub-b", "grandchild.jsonl"), "grandchild", "/tmp/grandchild-project",
                           [self.assistant_message(NOW, stop_reason="error", input=25, output=5, cache_read=2,
                                           cost={"total": 0.08})])
        result = self.scan()
        total = result["ranges"]["all"]
        self.assertEqual([total[k] for k in ("in", "out", "cr", "cw")], [175, 35, 37, 5])
        self.assertEqual(total["sessions"], 3)
        self.assertEqual(sorted(result["days"]["2026-12-15"]["sessions"]), ["child", "grandchild", "root"])
        self.assertAlmostEqual(total["cost"], 0.70)
        # 四个文件（含副本 root-copy）都读，但 root 与副本是同一会话，只算一份
        self.assertEqual(len(prime_agent.pi.jsonl_files(prime_agent.session_dirs(), resolve=True)), 4)
    def test_model_and_project_survive_and_an_unchanged_file_is_not_reparsed(self):
        session = os.path.join(self.agent_dir(), "sessions", "session.jsonl")
        self.write_jsonl_session(session, "session-id", "/tmp/prime-project",
                           [self.assistant_message(NOW, input=10, output=2, cost={"total": 0.12})])
        first = self.scan()
        with mock.patch.object(prime_agent, "read_session", side_effect=AssertionError("reparsed")):
            second = self.scan()
        self.assertEqual(second, first)
        self.assertEqual(first["days"]["2026-12-15"]["projects"], ["prime-project"])
        self.assertIn("/tmp/prime-project", first["project_usage_days"]["2026-12-15"])
        self.assertIn("metarouter/gpt-5.6-sol", [row["model_id"] for row in first["ranges"]["all"]["models"]])
    def test_session_dir_override_replaces_the_default_location(self):
        override = self.path("custom-sessions")
        os.environ["TOKEI_PRIME_AGENT_SESSION_DIR"] = override
        self.write_jsonl_session(os.path.join(override, "custom.jsonl"), "custom", "/tmp/custom",
                           [self.assistant_message(NOW, input=7, output=3, cost={"total": 0.01})])
        self.write_jsonl_session(os.path.join(self.agent_dir(), "sessions", "ignored.jsonl"), "ignored", "/tmp/x",
                           [self.assistant_message(NOW, input=99)])
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["in"], 7, "默认目录里的 ignored 会话不该被读到")
        self.assertEqual(result["days"]["2026-12-15"]["sessions"], ["custom"])
    def test_ledger_keeps_the_numbers_after_the_session_files_are_deleted(self):
        agent = self.agent_dir()
        self.write_jsonl_session(os.path.join(agent, "sessions", "session.jsonl"), "session-id", "/tmp/prime-project",
                           [self.assistant_message(NOW, input=10, output=2, cost={"total": 0.12})])
        self.addCleanup(ledger.deactivate)
        ledger_path = os.path.join(self.work, "ledger.json")

        def run():
            book = ledger.Ledger(ledger_path, today=date(2026, 12, 15)).open()
            ledger.activate(book)
            try:
                return self.scan()["ranges"]["all"]
            finally:
                ledger.deactivate()
                with mock.patch.object(ledger, "TODAY_FLUSH_INTERVAL", 0):
                    self.assertIsNone(book.flush())

        first = run()
        with open(ledger_path, encoding="utf-8") as handle:
            stored = json.load(handle)["tools"]["prime_agent"]
        self.assertEqual(len(stored), 1)
        stored_day = next(iter(stored.values()))
        self.assertEqual(stored_day["sessions"], ["session-id"])
        self.assertEqual(stored_day["projects"], ["prime-project"])

        shutil.rmtree(os.path.join(agent, "sessions"))
        second = run()
        total = lambda usage: usage["in"] + usage["out"] + usage["cr"] + usage["cw"] + usage["reason"]  # noqa: E731
        self.assertEqual(total(second), total(first))
        self.assertEqual(second["sessions"], 1)
    def test_wrapped_review_includes_prime_agent_tokens_cost_and_hours(self):
        day = {"in": 10, "out": 2, "cr": 3, "cw": 4, "reason": 1, "cost": 0.12, "hours": [0] * 8 + [20] + [0] * 15,
               "models": {"metarouter/gpt-5.6-sol": {"in": 10, "out": 2, "cr": 3, "cw": 4, "reason": 1, "cost": 0.12}},
               "sessions": ["session-id"], "projects": ["prime-project"]}
        inputs = Inputs({"prime_agent": {"days": {"2026-12-15": day}}}, {}, {}, date(2026, 12, 15))
        review = wrapped.build_wrapped(inputs, "1d")
        self.assertEqual(review["total_tokens"], 20)
        self.assertEqual(review["total_cost"], 0.12)
        self.assertEqual(sum(review["hours"]), 20)
