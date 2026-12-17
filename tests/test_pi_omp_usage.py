"""Pi / oh-my-pi 采集（新采集器 collector.tools.pi）：OMP 会话、路由组与占位模型名、会话目录去重。"""

import json, os, sys, unittest
_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)
from collector.core.cache import ToolCache  # noqa: E402
from collector.tools import pi  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402
STAMP = "2026-12-15T08:00:00+08:00"
class PiOmpUsageTests(CollectorTestCase):
    def write_session(self, root, records, name="session.jsonl"):
        path = os.path.join(root, "project", name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("\n".join(json.dumps(item) for item in records) + "\n")
        return path
    def scan(self):
        return pi.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_omp_sessions_reasoning_and_authoritative_cost_are_collected(self):
        self.write_session(self.path(".omp", "agent", "sessions"), [
            {"type": "session", "id": "omp-session", "cwd": "/tmp/omp-project"},
            {"type": "message", "timestamp": STAMP,
             "message": {"role": "assistant", "provider": "openai", "model": "gpt-5.5",
                         "usage": {"input": 100, "output": 20, "cacheRead": 30, "cacheWrite": 4,
                                   "reasoningTokens": 5, "cost": {"total": 0.42}}}}])
        usage = self.scan()["ranges"]["all"]
        self.assertEqual((usage["in"], usage["out"], usage["cr"], usage["cw"], usage["reason"]), (100, 20, 30, 4, 5))
        self.assertEqual(usage["in"] + usage["out"] + usage["cr"] + usage["cw"] + usage["reason"], 159)
        self.assertEqual(usage["sessions"], 1)
        self.assertAlmostEqual(usage["cost"], 0.42)
        saved = ToolCache(pi.TOOL, pi.RULES_VERSION, self.cache, valid_entry=pi.valid_entry).load()
        self.assertEqual(len(saved.files), 1)
    def models_for(self, record_message, session_id="pi-session"):
        self.write_session(self.path(".pi", "agent", "sessions"), [
            {"type": "session", "id": session_id, "cwd": "/tmp/pi-project"},
            *record_message[0],
            {"type": "message", "timestamp": STAMP, "message": record_message[1]}])
        return {row["model_id"]: row for row in self.scan()["ranges"]["all"]["models"]}
    def test_response_model_wins_over_a_routing_group_request(self):
        # 经网关选路由组时 message.model 是 group/<id>，它不是一个模型；回包里的 responseModel 才是真正作答的成员
        models = self.models_for(([{"type": "model_change", "modelId": "group/auto-glm-5-3-flash"}],
                                  {"role": "assistant", "provider": "magpie", "model": "group/auto-glm-5-3-flash",
                                   "responseModel": "zcode/GLM-5.3-Flash", "usage": {"input": 100, "output": 20}}))
        self.assertEqual(sorted(models), ["zcode/GLM-5.3-Flash"])
        self.assertEqual(models["zcode/GLM-5.3-Flash"]["in"], 100, "按实际作答的成员计入")
    def test_placeholder_response_model_is_ignored_in_favour_of_the_request(self):
        # 厂商把真实名报成 auto 时，不能说这个模型叫 Auto
        models = self.models_for(([], {"role": "assistant", "provider": "qoder", "model": "Qwen3.8-Flash",
                                       "responseModel": "auto", "usage": {"input": 100, "output": 20}}))
        self.assertEqual(sorted(models), ["qoder/Qwen3.8-Flash"])
    def test_alias_of_a_session_root_counts_once_and_zero_reasoning_still_wins(self):
        real_root = self.path("sessions")
        alias_root = self.path("alias")
        os.makedirs(real_root)
        os.symlink(real_root, alias_root)
        os.environ["OMP_CODING_AGENT_SESSION_DIR"] = real_root
        os.environ["PI_CODING_AGENT_SESSION_DIR"] = alias_root
        os.environ["PI_CODING_AGENT_DIR"] = self.path("missing")
        # 同一目录的别名只算一次；不存在的目录不进列表
        self.assertEqual(pi.session_dirs(), [os.path.realpath(real_root)])
        # 第一个出现的字段为准，0 也算“出现”
        self.assertEqual(pi.usage_int({"reasoning": 0, "reasoningTokens": 9}, "reasoning", "reasoningTokens"), 0)
