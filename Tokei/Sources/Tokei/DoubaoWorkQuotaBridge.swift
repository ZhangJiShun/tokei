import AppKit
import WebKit

/// 豆包网页的登录态完全归 Tokei 自己（独立的 WebKit 会话），不读取任何其他应用的凭据。
@MainActor final class DoubaoWorkQuotaBridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate, NSWindowDelegate {
    static let shared: DoubaoWorkQuotaBridge = DoubaoWorkQuotaBridge()
    static let changed: Notification.Name = Notification.Name(rawValue: "TokeiDoubaoWorkQuotaChanged")
    static let defaultsKey: String = "doubaoWorkQuotaEnabled"
    private static let quotaPageURL = URL(string:
        "https://www.doubao.com/member/quota-management" + "?platform=desktop&is_work=1&is_setting_iframe=1&locale=zh")!
    private let messageNonce = UUID().uuidString
    private var isRunning = false
    private var pollTimer: Timer?
    private var deadlineWork: DispatchWorkItem?
    private var systemObservers: [(NotificationCenter, NSObjectProtocol)] = []
    private var suspendReasons: Set<String> = []
    private var isSuspended: Bool { !suspendReasons.isEmpty }
    private var resumeWork: DispatchWorkItem?
    private var webView: Optional<WKWebView> = nil
    private var window: Optional<NSWindow> = nil
    private var statusText: NSTextField?
    private var gotReply = false
    private var cachedQuota: DoubaoQuotaSnapshot?
    private var panelShown = false
    private var lastActiveAt = Date.distantPast
    private static let fastInterval: TimeInterval = 300
    private static let slowInterval: TimeInterval = 900

    private var pollInterval: TimeInterval {
        (panelShown || Date().timeIntervalSince(lastActiveAt) < 1800)
            ? Self.fastInterval : Self.slowInterval
    }

    private var cacheFileURL: URL {
        TokeiPaths.doubaoWorkQuotaCacheFile
    }

    /// 已开启、没在休眠/锁屏，且登录没失效：此时才该排定时刷新。
    private var shouldPoll: Bool {
        isRunning && !isSuspended && cachedQuota?.snapshotState != "login_required"
    }

    /// 「连接」窗口正开着（可见或最小化）：登录要用页面，别卸。
    private var loginWindowOpen: Bool {
        window?.isVisible == true || window?.isMiniaturized == true
    }

    /// 定时器离触发还远于一个活跃周期时，拉近到一个活跃周期。
    private func pullPollForward() {
        if (pollTimer?.fireDate.timeIntervalSinceNow ?? .infinity) > Self.fastInterval {
            scheduleTimer(after: Self.fastInterval)
        }
    }

    /// 读数距今的秒数；没有读数返回 nil。
    private var cachedAge: Int? {
        cachedQuota?.updatedEpoch.map { Int(Date().timeIntervalSince1970) - $0 }
    }

    func setPanelVisible(_ visible: Bool) {
        panelShown = visible
        if visible { suspendReasons.removeAll() }
        guard visible, shouldPoll else { return }
        pullPollForward()
        if let age = cachedAge, age >= Int(Self.fastInterval) { refresh() }
    }

    func noteActivity() {
        lastActiveAt = Date()
        guard shouldPoll else { return }
        pullPollForward()
    }

    /// 休眠、息屏、锁屏、屏保：开始时暂停一切刷新并尽量卸掉页面，结束后等 5 秒再恢复。
    private func installPowerObserversIfNeeded() {
        guard systemObservers.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        let triggers: [(center: NotificationCenter, begin: Notification.Name, end: Notification.Name, reason: String)] = [
            (workspace, NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification, "sleep"),
            (workspace, NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification, "screens"),
            (distributed, Notification.Name("com.apple.screenIsLocked"),
             Notification.Name("com.apple.screenIsUnlocked"), "locked"),
            (distributed, Notification.Name("com.apple.screensaver.didstart"),
             Notification.Name("com.apple.screensaver.didstop"), "screensaver"),
        ]
        for trigger in triggers {
            let began = trigger.center.addObserver(forName: trigger.begin, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pause(for: trigger.reason) }
            }
            let ended = trigger.center.addObserver(forName: trigger.end, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resume(from: trigger.reason) }
            }
            systemObservers += [(trigger.center, began), (trigger.center, ended)]
        }
    }

    private func pause(for reason: String) {
        suspendReasons.insert(reason)
        resumeWork?.cancel()
        resumeWork = nil
        deadlineWork?.cancel()
        pollTimer?.invalidate()
        pollTimer = nil
        if !loginWindowOpen { unloadWebView() }
    }

    private func resume(from reason: String) {
        suspendReasons.remove(reason)
        guard shouldPoll else { return }
        resumeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.rearmAfterWake() }
        }
        resumeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    /// 醒来后读数还新就等到它过期再刷，否则立刻刷一次。
    private func rearmAfterWake() {
        guard shouldPoll else { return }
        let interval = pollInterval
        if let age = cachedAge, age >= 0, Double(age) < interval {
            scheduleTimer(after: max(15, interval - Double(age)))
        } else {
            scheduleTimer(after: interval)
            refresh()
        }
    }

    private func scheduleTimer(after delay: TimeInterval? = nil) {
        guard isRunning, !isSuspended else { return }
        pollTimer?.invalidate()
        let interval = delay ?? pollInterval
        let tick = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pollTimer = nil
                self.scheduleTimer(after: self.pollInterval)
                self.refresh()
            }
        }
        tick.tolerance = min(max(10, interval * 0.15), 90)
        RunLoop.main.add(tick, forMode: .common)
        pollTimer = tick
    }

    func configure(enabled turnOn: Bool) {
        if turnOn, isRunning, pollTimer != nil { return }
        isRunning = turnOn
        pollTimer?.invalidate()
        pollTimer = nil
        resumeWork?.cancel()
        resumeWork = nil
        if !turnOn {
            deadlineWork?.cancel()
            self.window?.orderOut(nil)
            unloadWebView(force: true)
            return
        }
        installPowerObserversIfNeeded()
        if cachedQuota == nil, let data = try? Data(contentsOf: cacheFileURL), data.count <= 65_536 {
            cachedQuota = try? JSONDecoder().decode(DoubaoQuotaSnapshot.self, from: data)
        }
        if cachedQuota?.snapshotState == "login_required" {
            return
        }
        let interval = pollInterval
        if cachedQuota?.snapshotState == "connected",
           let updated = cachedQuota?.updatedEpoch {
            let age = Int(Date().timeIntervalSince1970) - updated
            if age >= 0 && Double(age) < interval {
                // 冷启动时本地快照仍在有效期内：延后到剩余有效期再碰 WebKit，不无故拉起 Networking XPC。
                scheduleTimer(after: max(15, interval - Double(age)))
                return
            }
        }
        scheduleTimer(after: interval)
        self.refresh()
    }

    func connect() -> Void {
        suspendReasons.removeAll()
        UserDefaults.standard.set(true, forKey: DoubaoWorkQuotaBridge.defaultsKey)
        guard SyncManager.setDoubaoWorkQuotaEnabled(true) else { return }
        guard makeWebView() else { return }
        if !isRunning { configure(enabled: true) }
        if window == nil, let webView { window = makeConnectWindow(hosting: webView) }
        self.window?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        if self.webView?.url == nil { self.loadQuotaPage() }
    }

    /// 「连接豆包工作额度」窗口：顶部说明 + 状态 + 「读取额度」按钮，下面整块是登录页。
    private func makeConnectWindow(hosting page: WKWebView) -> NSWindow {
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 760),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
        panel.title = L("连接豆包工作额度")
        panel.minSize = NSSize(width: 600, height: 560)
        panel.isReleasedWhenClosed = false
        panel.delegate = self

        let intro = NSTextField(wrappingLabelWithString:
            L("额度连接为试验功能，登录兼容性仍在验证。") + "\n"
            + L("请在豆包官网完成登录。登录状态在 Tokei 中保留，后续静默刷新；不会读取其他应用的登录凭据。"))
        intro.font = .systemFont(ofSize: 12)
        intro.textColor = .secondaryLabelColor
        let status = NSTextField(labelWithString: L("登录后点击“读取额度”"))
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        statusText = status
        let readButton = NSButton(title: L("读取额度"), target: self, action: #selector(manualRefresh))
        let statusRow = NSStackView(views: [status, readButton])
        statusRow.orientation = .horizontal
        statusRow.distribution = .fill
        let top = NSStackView(views: [intro, statusRow])
        top.orientation = .vertical
        top.alignment = .leading
        top.spacing = 8

        let root = NSView()
        [top, page].forEach { piece in
            piece.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(piece)
        }
        NSLayoutConstraint.activate([
            top.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            top.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            top.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            page.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 12),
            page.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            page.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        panel.contentView = root
        panel.center()
        return panel
    }

    @objc private func manualRefresh() { self.loadQuotaPage() }

    /// 后台静默刷新：先看 Tokei 自己保存的豆包登录项还在不在。不在就直接标「登录已过期」并停掉定时器，
    /// 不再每 5 分钟打开一次页面空等 45 秒（2026-11 的实际情况：登录 11-06 过期，界面却一直写「等下一次读数」）。
    private func refresh() -> Void {
        guard isRunning, !isSuspended, !loginWindowOpen else { return }
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [weak self] cookies in
            MainActor.assumeIsolated {
                guard let self, self.isRunning, !self.isSuspended, !self.loginWindowOpen else { return }
                guard Self.hasLoginCookie(cookies) else {
                    self.markLoginRequired()
                    return
                }
                guard self.makeWebView() else { return }
                self.loadQuotaPage()
            }
        }
    }

    /// 只看名字和有效期，不读值。豆包官网登录后会带 sessionid / sid_tt 之类的会话 cookie。
    nonisolated static func hasLoginCookie(_ cookies: [HTTPCookie], now: Date = Date()) -> Bool {
        let sessionNames: Set<String> = ["sessionid", "sessionid_ss", "sid_tt", "sid_guard"]
        return cookies.contains { cookie in
            let host = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
            let onDoubao = host == "doubao.com" || host.hasSuffix(".doubao.com")
            let notExpired = cookie.expiresDate.map { $0 > now } ?? true
            return onDoubao && sessionNames.contains(cookie.name) && notExpired
        }
    }

    /// 把当前读数的状态改成 `status`（没有读数就新建一份只带状态的）并存盘，提示用户去登录。
    private func settle(as status: String) {
        deadlineWork?.cancel()
        var current = cachedQuota ?? DoubaoQuotaSnapshot(snapshotState: status)
        current.snapshotState = status
        cachedQuota = current
        save(current)
        statusText?.stringValue = L("尚未读取到额度，请确认登录后点击“读取额度”")
        unloadWebViewSoon()
    }

    /// 登录失效：保留上次读到的窗口和额度包（界面写「某日的读数」），状态改成 login_required，并停掉后台刷新。
    private func markLoginRequired() {
        pollTimer?.invalidate()
        pollTimer = nil
        settle(as: "login_required")
    }

    /// 放到下一轮主线程再卸页面：此刻往往正处在这个页面自己的回调里。
    private func unloadWebViewSoon() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.unloadWebView() }
        }
    }

    /// 后台静默刷新读完（或失败、超时）就把页面整个卸掉：豆包官网的脚本会一直跑，常驻约 0.9% CPU。
    /// 登录态在 websiteDataStore.default() 里，销毁页面不影响。「连接」窗口可见或最小化时不卸（登录要用）。
    private func unloadWebView(force: Bool = false) {
        deadlineWork?.cancel()
        guard let view = webView else { return }
        if !force, loginWindowOpen { return }
        view.stopLoading()
        view.navigationDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "tokeiDoubaoQuota")
        view.configuration.userContentController.removeAllUserScripts()
        view.loadHTMLString("", baseURL: nil)
        view.removeFromSuperview()
        webView = nil
        if !loginWindowOpen {
            window?.delegate = nil
            window?.contentView = nil
            window = nil
            statusText = nil
        }
    }

    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.loginWindowOpen else { return }
                self.unloadWebView(force: true)
            }
        }
    }

    /// 找页面脚本：安装包里的资源优先；开发时直接从仓库根目录取。
    private func quotaScriptURL() -> URL? {
        if let bundled = Bundle.main.url(forResource: "doubaowork-quota", withExtension: "js") { return bundled }
        guard Bundle.main.bundleURL.pathExtension != "app" else { return nil }
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        return root.appendingPathComponent("doubaowork-quota.js")
    }

    private func makeWebView() -> Swift.Bool {
        guard webView == nil else { return true }
        guard let url = quotaScriptURL(), let script = try? String(contentsOf: url, encoding: .utf8) else {
            self.unavailable()
            return Bool(false)
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.userContentController.add(self, name: "tokeiDoubaoQuota")
        // 页面脚本里的占位串换成本次启动的随机口令：只有带对口令的消息才会被接受
        config.userContentController.addUserScript(WKUserScript(
            source: script.replacingOccurrences(of: "__TOKEI_DOUBAO_NONCE__", with: messageNonce),
            injectionTime: WKUserScriptInjectionTime.atDocumentStart, forMainFrameOnly: true))
        let page = WKWebView(frame: NSRect(x: 0, y: 0, width: 780, height: 650), configuration: config)
        page.navigationDelegate = self
        webView = page
        return Bool(true)
    }

    private func loadQuotaPage() -> Void {
        guard isRunning, let webView else { return }
        deadlineWork?.cancel()
        gotReply = false
        statusText?.stringValue = L("正在读取官方额度…")
        let request = URLRequest(url: Self.quotaPageURL, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 30)
        webView.load(request)
        let timeoutJob = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { () -> Void in
                guard let owner = self, owner.isRunning, !owner.gotReply else { return }
                owner.unavailable()
            }
        }
        deadlineWork = timeoutJob
        DispatchQueue.main.asyncAfter(deadline: DispatchTime.now() + 45, execute: timeoutJob)
    }

    /// 只信任豆包自己的主页面、https、带着本次随机口令的消息；数据超过 64KB 或解不开就丢掉。
    private func acceptedQuota(from message: WKScriptMessage) -> DoubaoQuotaSnapshot? {
        let origin = message.frameInfo.securityOrigin
        guard message.name == "tokeiDoubaoQuota", message.frameInfo.isMainFrame,
              origin.protocol == "https", ["www.doubao.com", "doubao.com"].contains(origin.host),
              let body = message.body as? [String: Any], body["nonce"] as? String == messageNonce,
              let value = body["snapshot"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: value), data.count <= 65_536
        else { return nil }
        return try? JSONDecoder().decode(DoubaoQuotaSnapshot.self, from: data)
    }

    func userContentController(_ controller: WKUserContentController,
                               didReceive payload: WKScriptMessage) {
        guard isRunning, var quota = acceptedQuota(from: payload) else { return }
        if quota.snapshotState == "login_required" {
            gotReply = true
            markLoginRequired()
            return
        }
        guard quota.snapshotState == "connected" else { return }
        quota.updatedEpoch = Int(Date().timeIntervalSince1970)
        gotReply = true
        deadlineWork?.cancel()
        cachedQuota = quota
        self.save(quota)
        scheduleTimer(after: pollInterval)
        statusText?.stringValue = L("已连接，后续每 5 分钟静默刷新")
        unloadWebViewSoon()
    }

    private func unavailable() -> Void {
        guard isRunning else { return }
        settle(as: "unavailable")
    }

    private func save(_ quota: DoubaoQuotaSnapshot) {
        guard let encoded = try? JSONEncoder().encode(quota) else { return }
        let file = cacheFileURL
        func persist() throws {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try encoded.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            NotificationCenter.default.post(name: DoubaoWorkQuotaBridge.changed, object: nil)
        }
        do { try persist() } catch {
            // 本地写失败也不能弹出任何登录或授权窗口，静默放过
        }
    }

    /// 用户自己取消的加载（NSURLErrorCancelled）不算失败。
    private func treatAsFailure(_ error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { unavailable() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        treatAsFailure(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation _: WKNavigation!,
                 withError failure: Error) {
        treatAsFailure(failure)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        unavailable()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Swift.Void) {
        let scheme = action.request.url?.scheme?.lowercased() ?? ""
        let permitted: Set<String> = ["https", "about"]
        decisionHandler(permitted.contains(scheme) ? .allow : .cancel)
    }
}
