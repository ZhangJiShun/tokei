"""钥匙串授权“后台读取永不弹框、升级不丢授权”的验收，改成不碰任何真实钥匙串的版本。

旧版在一次性 CI 机器上建临时钥匙串、用 Swift 编译真实助手来验证访问控制。新版不读写任何钥匙串（真实的或临时的），
也不会弹系统授权框：钥匙串换成一个假助手脚本，它按“钥匙串状态文件”回报 Security 框架的状态码
（0 正常、-25308 要交互但不允许、-25293 访问控制拒绝）。能验证的是采集器这一侧的流程和参数：
- 只用 `--grok-bot-data-json` 启动助手，标准输入关闭、没有终端，助手拿到的是授权标记的副本；
- 助手被锁住、不被信任、或把标记删掉时，原授权标记和助手可执行文件逐字节不变，临时副本不残留；
- 授权标记不在时从不启动助手；助手被暂停（blocked）时不启动；
- 采集器自己的代码里没有任何直接读钥匙串的调用。
验证不到的（Swift 助手在真实钥匙串访问控制下的行为）见 tests/swift 和 Tokei/Sources/GrokBotBridge。"""
import hashlib
import json
import os
import re
import sys
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "collector"))

from collector.quotas import grok_bot_helper as helper  # noqa: E402
from collector.quotas.context import Context  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PAYLOAD = {"quotaFetched": True, "usageFetched": False,
           "sandUsage": {"hasNonZeroIncludedLimit": True, "usagePercent": 42}}
# 假的 Security 框架状态码
OK, NOT_ALLOWED, AUTH_FAILED = 0, -25308, -25293


class GrokBotKeychainContractTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.marker = os.path.join(self.work, "authorization-marker")
        with open(self.marker, "w", encoding="utf-8") as handle:
            handle.write("historical-consent\n")
        self.keychain_state = os.path.join(self.work, "fake-keychain-state")
        self.status_file = os.path.join(self.work, "query-status")
        self.seen_marker = os.path.join(self.work, "marker-seen-by-helper")
        self.set_keychain("authorized")
        self.trusted = self.make_helper("helper-trusted", trusted=True)
        self.untrusted = self.make_helper("helper-untrusted", trusted=False)
        self.processes = []
        real_spawn = helper._spawn

        def spawn(argv, env):
            process = real_spawn(argv, env)
            self.processes.append(process)
            return process

        patcher = mock.patch.object(helper, "_spawn", side_effect=spawn)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.addCleanup(self.reap)
        self.state_dir = os.path.dirname(helper.files()[0])

    def reap(self):
        for process in self.processes:
            try:
                process.wait(5)
            except Exception:
                pass
            helper._PROCESSES.pop(process.pid, None)

    def set_keychain(self, state):
        with open(self.keychain_state, "w", encoding="utf-8") as handle:
            handle.write(state)

    def make_helper(self, name, trusted):
        script = os.path.join(self.work, name)
        with open(script, "w", encoding="utf-8") as handle:
            handle.write(
                "#!/bin/sh\n"
                'test "$1" = "--grok-bot-data-json" || exit 99\n'
                # 后台读取没有终端：不可能有任何交互提示
                "test ! -t 0 || exit 97\n"
                'test -f "$TOKEI_GROK_BOT_AUTH_MARKER" || exit 98\n'
                f'echo "$TOKEI_GROK_BOT_AUTH_MARKER" > "{self.seen_marker}"\n'
                f'state=$(cat "{self.keychain_state}")\n'
                'status=0\n'
                f'[ "$state" = locked ] && status={NOT_ALLOWED}\n'
                f'{"" if trusted else f"status={AUTH_FAILED}"}\n'
                f'echo "$status" > "{self.status_file}"\n'
                # 读失败时旧版会把授权标记删掉
                '[ "$status" = 0 ] || { rm -f "$TOKEI_GROK_BOT_AUTH_MARKER"; exit 2; }\n'
                f"printf '%s' '{json.dumps(PAYLOAD)}'\n")
        os.chmod(script, 0o700)
        return script

    def digest_of(self, path):
        with open(path, "rb") as handle:
            sha = hashlib.sha256(handle.read()).hexdigest()
        return {"sha256": sha, "mtime_ns": os.stat(path).st_mtime_ns}

    def snapshots(self):
        try:
            return [name for name in os.listdir(self.state_dir) if name.startswith(".grok-bot-consent-")]
        except OSError:
            return []

    def ctx(self, helper_path, **extra):
        return Context(env={"HOME": self.home, "PATH": "/usr/bin:/bin", "TOKEI_GROK_BOT_HELPER": helper_path,
                            "TOKEI_GROK_BOT_AUTH_MARKER": self.marker, "TOKEI_GROK_BOT_HELPER_BLOCKED": "0",
                            **extra})

    def read(self, name, helper_path, expected_success=True):
        """像后台采集那样启动一次助手并取结果，随后核对原授权标记和助手文件没变。"""
        before_marker, before_helper = self.digest_of(self.marker), self.digest_of(helper_path)
        for path in (self.status_file, self.seen_marker, helper.files()[0]):
            if os.path.exists(path):
                os.remove(path)
        ctx = self.ctx(helper_path)
        self.assertEqual(helper.start(ctx, name), (True, True))
        self.assertEqual(self.processes[-1].wait(timeout=8), 0 if expected_success else 2)
        payload = helper.take_result(ctx, name)
        with open(self.status_file, encoding="utf-8") as handle:
            status = int(handle.read())
        if expected_success:
            self.assertEqual((status, payload), (OK, PAYLOAD))
        else:
            self.assertIsNone(payload)
            # 只有“静默的交互不允许/访问控制拒绝”才算可以接受；用户取消（-128）说明弹过框
            self.assertIn(status, (NOT_ALLOWED, AUTH_FAILED))
        with open(self.seen_marker, encoding="utf-8") as handle:
            given = handle.read().strip()
        self.assertNotEqual(given, self.marker, "助手拿到的应是授权标记的副本，不是原件")
        self.assertEqual(self.digest_of(self.marker), before_marker)
        self.assertEqual(self.digest_of(helper_path), before_helper)
        self.assertEqual(self.snapshots(), [])
        return status

    def test_upgrade_preserves_authorization_and_background_reads_never_prompt(self):
        original = self.digest_of(self.marker)
        self.read("authorized-before-upgrade", self.trusted)
        self.set_keychain("locked")
        self.assertEqual(self.read("locked-keychain", self.trusted, expected_success=False), NOT_ALLOWED)
        self.set_keychain("authorized")
        self.read("unlock-reuses-existing-grant", self.trusted)
        # 升级后新的助手不在授权名单里：反复读都只会静默失败，原授权不动
        for attempt in range(3):
            self.assertEqual(self.read(f"untrusted-new-binary-{attempt}", self.untrusted, expected_success=False),
                             AUTH_FAILED)
        self.read("old-helper-still-authorized", self.trusted)

        # 授权标记不在时从不启动助手；恢复后不需要重新授权
        saved = self.marker + ".saved"
        os.rename(self.marker, saved)
        with mock.patch.object(helper, "_spawn") as no_launch:
            self.assertEqual(helper.start(self.ctx(self.trusted), "missing-consent"), (False, False))
        no_launch.assert_not_called()
        os.rename(saved, self.marker)
        self.assertEqual(self.digest_of(self.marker), original)
        self.read("grant-restored-without-reauthorization", self.trusted)

        # 助手被暂停（blocked）时一次也不启动
        with mock.patch.object(helper, "_spawn") as no_launch:
            self.assertEqual(helper.start(self.ctx(self.trusted, TOKEI_GROK_BOT_HELPER_BLOCKED="1"), "blocked"),
                             (False, False))
        no_launch.assert_not_called()

        # 连续刷新（每次都是新的进程，像应用重启后那样）：授权标记始终不变
        for iteration in range(3):
            self.read(f"upgrade-refresh-{iteration}", self.trusted)
        self.assertEqual(self.digest_of(self.marker), original)

    def test_collector_never_touches_the_keychain_itself(self):
        # 读钥匙串只由助手做；采集器的额度模块里不能有任何直接访问钥匙串的写法
        forbidden = re.compile(r"SecItem|find-generic-password|add-generic-password|delete-generic-password"
                               r"|find-internet-password|security\s+unlock-keychain|import keyring|\bkeyring\.")
        folder = os.path.join(REPO, "collector")
        offenders = []
        for base, _dirs, names in os.walk(folder):
            for name in names:
                if name.endswith(".py"):
                    path = os.path.join(base, name)
                    with open(path, encoding="utf-8") as handle:
                        if forbidden.search(handle.read()):
                            offenders.append(os.path.relpath(path, REPO))
        self.assertEqual(offenders, [])
        # 助手之外，采集器从不通过 ctx.run 跑 security 命令
        ctx = self.ctx(self.trusted)
        ctx.run = mock.Mock(side_effect=AssertionError("collector must not run commands for the keychain"))
        helper.start(ctx, "no-command")
        ctx.run.assert_not_called()


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
