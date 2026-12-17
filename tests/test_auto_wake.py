import unittest

from _swift_harness import CORE_SRC, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift
from codex_support import FakeCtx
from collector.quotas import codex as quota
from rewrite_support import CollectorTestCase


class AutoWakeTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_unified_wake_core_exhaustive_invariants(self):
        result = run_swift_check(
            [
                CORE_SRC / "WakeCore.swift",
                SWIFT_TESTS_DIR / "WakeCoreCheck.swift",
            ]
        )
        self.assertIn("wake core checks passed", result.stdout)

    @skip_unless_macos_swift()
    def test_claude_parser_and_state_machine(self):
        result = run_swift_check(
            [
                CORE_SRC / "WakeCore.swift",
                CORE_SRC / "AutoWakeCore.swift",
                SWIFT_TESTS_DIR / "AutoWakeCheck.swift",
            ]
        )
        self.assertIn("auto wake checks passed", result.stdout)

    @skip_unless_macos_swift()
    def test_codex_trust_and_output_parser(self):
        result = run_swift_check(
            [
                CORE_SRC / "WakeCore.swift",
                CORE_SRC / "CodexWakeCore.swift",
                SWIFT_TESTS_DIR / "CodexWakeCheck.swift",
            ]
        )
        self.assertIn("codex wake checks passed", result.stdout)

    @skip_unless_macos_swift()
    def test_antigravity_usage_and_wake_parser(self):
        result = run_swift_check(
            [
                CORE_SRC / "WakeCore.swift",
                CORE_SRC / "AntigravityWakeCore.swift",
                SWIFT_TESTS_DIR / "AntigravityWakeCheck.swift",
            ]
        )
        self.assertIn("antigravity wake checks passed", result.stdout)

    def test_claude_wake_command_stays_minimal_and_isolated(self):
        source = (SRC / "ClaudeWakeProvider.swift").read_text()
        # 唤醒必须是最小请求：不带工具定义、不写会话历史；不能用 --bare（不读钥匙串）。
        self.assertIn('"--tools", ""', source)
        self.assertIn('"--no-session-persistence"', source)
        self.assertNotIn("--bare", source.replace("禁用 `--bare`", "").replace("不能用 `--bare`", ""))
        # 环境里的 API Key / 令牌 / 配置目录必须剔除，否则会唤醒错账号。
        for name in ("ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CONFIG_DIR"):
            self.assertIn(f'"{name}"', source)
        # 一键重登直接走 `auth login --claudeai` 并支持预填 `--email`。
        self.assertIn("auth login --claudeai", source)
        self.assertIn("--email", source)

    def test_sleep_does_not_count_as_failure(self):
        # 合盖时系统会暗唤醒几秒又睡回去：超时按醒着的时间算，暗唤醒期间不启动检查，醒来清退避。
        runtime = (SRC / "WakeSchedulerRuntime.swift").read_text()
        runner = (CORE_SRC / "SubprocessRunner.swift").read_text()
        orchestrator = (SRC / "WakeOrchestrator.swift").read_text()
        self.assertIn("useUptimeClock: true", runtime)
        self.assertIn("systemUptime + max(0.1, timeout)", runner)
        self.assertIn("willSleepNotification", orchestrator)
        self.assertIn("guard systemAwake else", orchestrator)
        self.assertIn("failureStreak.removeAll()", orchestrator)

    def test_codex_wake_stays_out_of_stats(self):
        source = (SRC / "CodexWakeProvider.swift").read_text()
        self.assertIn('"--ephemeral"', source)
        self.assertIn('"--ignore-user-config"', source)
        self.assertIn('"read-only"', source)
        self.assertIn('"OPENAI_API_KEY"', source)

    def test_no_extra_quota_reads_and_no_legacy_spin_bug(self):
        # 打开账号页不强制重读 /usage；客户端已有新读数的账号窗口中途不打接口；
        # 调度器通过 WakeStateMachine.nextScheduledDue 计算到期，杜绝 .needsLogin 2 秒死循环。
        view = (SRC / "WakeSectionView.swift").read_text()
        self.assertNotIn("refreshStatuses", view)
        orchestrator = (SRC / "WakeOrchestrator.swift").read_text()
        self.assertIn("WakeStateMachine.nextScheduledDue", orchestrator)
        self.assertNotIn("status == .needsLogin ? now", orchestrator)
        provider = (SRC / "ClaudeWakeProvider.swift").read_text()
        self.assertIn("desktopCovers", provider)
        # 后台写完 CLI 读数必须作废扫描复用缓存并通知外层刷新。
        self.assertIn("invalidateClaudeQuotaScanReuse()", provider)
        self.assertIn("onUsageRefreshNeeded", orchestrator)
        # 登录目录自愈必须过滤掉包含状态/日志的 ~/.tokei 根目录，并校验凭据指纹防自触发闪烁循环。
        self.assertNotIn("dirs.append(root.path)", provider)
        self.assertIn("WakeAuthWatchFilter.safeWatchedDirectories", orchestrator)
        self.assertIn("WakeAuthWatchFilter.matchingTargets", orchestrator)
        self.assertIn("credentialSignature(", orchestrator)

    def test_manager_never_reads_credentials(self):
        text = "".join(
            p.read_text()
            for p in (
                CORE_SRC / "WakeCore.swift",
                CORE_SRC / "AutoWakeCore.swift",
                CORE_SRC / "CodexWakeCore.swift",
                SRC / "WakeOrchestrator.swift",
                SRC / "ClaudeWakeProvider.swift",
                SRC / "CodexWakeProvider.swift",
            )
        )
        self.assertNotIn("SecItemCopyMatching", text)
        self.assertNotIn("find-generic-password", text)
        self.assertNotIn("api.anthropic.com", text)


# 临时 HOME 的测试单独成类：换了 HOME 会让上面 Swift 编译缓存换位置
class CodexLoginExpiredTests(CollectorTestCase):
    def test_codex_live_limits_distinguishes_401_auth_expired_from_network_error(self):
        # 新采集器：实时额度被拒（401）→ 记登录过期；换新令牌后解除；普通网络故障不算过期。
        def cred(token):
            return quota.credentials({"tokens": {"access_token": token, "account_id": "acct-1"}})

        now = 1_800_000_000.0
        ctx = FakeCtx(now=now)
        ctx.route("wham/usage", {}, status=401)
        first = cred("tok-1")
        self.assertIsNone(quota.fetch_live(ctx, first, now))
        self.assertEqual(len(ctx.calls), 1)
        self.assertTrue(quota.login_expired(first))

        # 换新 token 重新登录后令牌指纹变化，过期标记立刻解除（不必再联网）
        second = cred("tok-2")
        self.assertFalse(quota.login_expired(second))

        # 普通网络故障（连不上）不标为登录过期；同一令牌上次的过期标记也被清掉
        offline = FakeCtx(now=now + 400)
        quota.fetch_live(offline, first, now + 400)
        self.assertEqual(len(offline.calls), 1)
        self.assertFalse(quota.login_expired(first))

        # 再次被拒又会标上；403 同样算
        denied = FakeCtx(now=now + 800)
        denied.route("wham/usage", {}, status=403)
        quota.fetch_live(denied, first, now + 800)
        self.assertTrue(quota.login_expired(first))
        # 拿到有效读数后恢复
        good = FakeCtx(now=now + 1200)
        good.route("wham/usage", {"rate_limit": {"primary_window": {
            "used_percent": 5, "limit_window_seconds": 604800, "reset_at": int(now) + 86400}}})
        self.assertIsNotNone(quota.fetch_live(good, first, now + 1200))
        self.assertFalse(quota.login_expired(first))


if __name__ == "__main__":
    unittest.main()
