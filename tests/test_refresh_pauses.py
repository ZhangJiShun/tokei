import unittest
from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class RefreshPauseTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_schedule_policy(self):
        result = run_swift_check([SRC / 'BackgroundPausePolicy.swift', SWIFT_TESTS_DIR / 'BackgroundPauseCheck.swift'])
        self.assertIn('background pause checks passed', result.stdout)

    def test_pause_wiring(self):
        app = (SRC / 'AppDelegate.swift').read_text()
        store = (SRC / 'AppStore.swift').read_text()
        self.assertIn('private var updateTimer: Timer?', app)
        self.assertIn('store.setAutoSyncPaused(true)', app)
        self.assertIn('store.setAutoSyncPaused(false)', app)
        self.assertIn('updateTimer?.invalidate()', app)
        self.assertIn('guard !autoSyncPaused', store)
        self.assertIn('BackgroundPausePolicy.delay', store)
        paused = store[store.index('func setAutoSyncPaused'):store.index('func stopAutoSync')]
        self.assertIn('autoSyncStartupWorkItem?.cancel()', paused)
        self.assertIn('autoSyncTimer?.invalidate()', paused)
        self.assertIn('BackgroundPausePolicy.delay', app)
        # 打开面板会清空遗留的暂停原因（防漏收解锁通知），同步与检查更新也要一起恢复。
        show = app[app.index('private func showPanel'):]
        show = show[:show.index('refreshPauseReasons.removeAll()') + 200]
        self.assertIn('store.setAutoSyncPaused(false)', show)
        self.assertIn('scheduleUpdateCheck()', show)

    def test_screen_wake_and_provider_signature_wiring(self):
        source = (SRC / 'WakeOrchestrator.swift').read_text()
        # 显示器熄屏但电脑醒着时，自动唤醒仍要到点执行；只拦 Power Nap 暗唤醒。
        self.assertNotIn('screensDidSleepNotification', source)
        self.assertIn('CGGetOnlineDisplayList', source)
        self.assertIn('isAnyDisplayAwake: @escaping', source)
        self.assertIn('guard self.isAnyDisplayAwake()', source)
        self.assertIn('providerOrder.flatMap', source)
        signature = source[source.index('private func preferenceSignature'):source.index('private func setState')]
        self.assertIn('targets(for: toolId)', signature)
        self.assertIn('isAutoWakeEnabled($0.id)', signature)
        self.assertIn(r'\(toolId):\($0.id.key)', signature)
        self.assertIn('guard force || queue.sync(execute: { systemAwake }) else { return }', source)
        self.assertIn('if !systemAwake && isAnyDisplayAwake() { systemAwake = true }', source)

    def test_pause_blocks_bypass_refreshes_expiry_and_mouse_monitors(self):
        app = (SRC / 'AppDelegate.swift').read_text(encoding='utf-8')
        card = (SRC / 'StatusHoverCard.swift').read_text(encoding='utf-8')

        # 暂停期间事件路径、桥接通知、定价回写、换号监听不得绕过定时器拉起刷新或重建到期定时器
        handle = app[app.index('private func handleToolActivity'):app.index('func observeToolTotals')]
        self.assertIn('guard refreshPauseReasons.isEmpty else { return }', handle)
        self.assertLess(handle.index('activityTracker.note('), handle.index('guard refreshPauseReasons.isEmpty else { return }'))

        expiry = app[app.index('private func scheduleDynamicExpiry'):app.index('private func fitStatusItemWidth')]
        self.assertIn('guard refreshPauseReasons.isEmpty', expiry)

        pauses = app[app.index('private func observeRefreshPauses'):app.index('private func observePanelEnvironment')]
        self.assertIn('activityExpiryTimer?.invalidate()', pauses)

        doubao_obs = app[app.index('DoubaoWorkQuotaBridge.changed'):app.index('PanelRoot.syncProviderQuotaConfigOnLaunch')]
        self.assertIn('refreshPauseReasons.isEmpty', doubao_obs)

        claude_watch = app[app.index('private func setUpClaudeAccountWatch'):app.index('private func seedToolActivityFromLogs')]
        self.assertIn('refreshPauseReasons.isEmpty', claude_watch)

        pricing = app[app.index('func autoFetchPricing()'):app.index('@objc func handleStatusItemClick')]
        self.assertIn('refreshPauseReasons.isEmpty', pricing)

        # 悬停卡片暂停时卸下鼠标监视，非暂停时在菜单栏带宽外直接拦截，不触发 NSEvent.mouseLocation / button.window
        paused_prop = card[card.index('var isPaused = false'):card.index('private let model')]
        self.assertIn('detachMonitors()', paused_prop)
        attach = card[card.index('func attach(to button: NSStatusBarButton)'):card.index('deinit {')]
        self.assertIn('isInMenuBarBand(event.locationInWindow)', attach)
        self.assertIn('isSuppressed()', attach)
