import AppKit
import WebKit

/// The app owns this website session. No other application's credentials are accessed.
@MainActor
final class DoubaoWorkQuotaBridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate, NSWindowDelegate {
    static let shared = DoubaoWorkQuotaBridge()
    static let changed = Notification.Name("TokeiDoubaoWorkQuotaChanged")
    static let defaultsKey = "doubaoWorkQuotaEnabled"
    private static let endpoint = URL(string:
        "https://www.doubao.com/member/quota-management?platform=desktop&is_work=1&is_setting_iframe=1&locale=zh")!
    private let nonce = UUID().uuidString
    private var enabled = false
    private var timer: Timer?
    private var timeout: DispatchWorkItem?
    private var powerObservers: [(NotificationCenter, NSObjectProtocol)] = []
    private var pauseReasons: Set<String> = []
    private var isSystemAsleep: Bool { !pauseReasons.isEmpty }
    private var wakeResumeWork: DispatchWorkItem?
    private var webView: WKWebView?
    private var window: NSWindow?
    private var statusLabel: NSTextField?
    private var received = false
    private var snapshot: DoubaoWorkQuota?
    private var isPanelVisible = false
    private var lastActivityAt = Date.distantPast
    private static let activeInterval: TimeInterval = 300
    private static let idleInterval: TimeInterval = 900

    private var refreshInterval: TimeInterval {
        (isPanelVisible || Date().timeIntervalSince(lastActivityAt) < 1800)
            ? Self.activeInterval : Self.idleInterval
    }

    private var cacheURL: URL {
        TokeiPaths.doubaoWorkQuotaCacheFile
    }

    func setPanelVisible(_ visible: Bool) {
        isPanelVisible = visible
        if visible {
            pauseReasons.removeAll()
        }
        guard visible, enabled, !isSystemAsleep, snapshot?.status != "login_required" else { return }
        if timer?.fireDate.timeIntervalSinceNow ?? .infinity > Self.activeInterval {
            scheduleTimer(after: Self.activeInterval)
        }
        if let updated = snapshot?.updated,
           Int(Date().timeIntervalSince1970) - updated >= Int(Self.activeInterval) {
            refresh()
        }
    }

    func noteActivity() {
        lastActivityAt = Date()
        guard enabled, !isSystemAsleep, snapshot?.status != "login_required" else { return }
        if (timer?.fireDate.timeIntervalSinceNow ?? .infinity) > Self.activeInterval {
            scheduleTimer(after: Self.activeInterval)
        }
    }

    private func installPowerObserversIfNeeded() {
        guard powerObservers.isEmpty else { return }
        let wc = NSWorkspace.shared.notificationCenter
        let dc = DistributedNotificationCenter.default()
        let pairs: [(NotificationCenter, Notification.Name, Notification.Name, String)] = [
            (wc, NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification, "sleep"),
            (wc, NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification, "screens"),
            (dc, Notification.Name("com.apple.screenIsLocked"), Notification.Name("com.apple.screenIsUnlocked"), "locked"),
            (dc, Notification.Name("com.apple.screensaver.didstart"), Notification.Name("com.apple.screensaver.didstop"), "screensaver"),
        ]
        for (center, pause, resume, reason) in pairs {
            powerObservers.append((center, center.addObserver(forName: pause, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pauseReasons.insert(reason)
                    self.wakeResumeWork?.cancel()
                    self.wakeResumeWork = nil
                    self.timeout?.cancel()
                    self.timer?.invalidate()
                    self.timer = nil
                    if self.window?.isVisible != true && self.window?.isMiniaturized != true {
                        self.unloadWebView()
                    }
                }
            }))
            powerObservers.append((center, center.addObserver(forName: resume, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pauseReasons.remove(reason)
                    guard self.enabled, !self.isSystemAsleep,
                          self.snapshot?.status != "login_required" else { return }
                    self.wakeResumeWork?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, self.enabled, !self.isSystemAsleep,
                                  self.snapshot?.status != "login_required" else { return }
                            let age = self.snapshot?.updated.map { Int(Date().timeIntervalSince1970) - $0 }
                            let interval = self.refreshInterval
                            if let age, age >= 0, Double(age) < interval {
                                self.scheduleTimer(after: max(15, interval - Double(age)))
                            } else {
                                self.scheduleTimer(after: interval)
                                self.refresh()
                            }
                        }
                    }
                    self.wakeResumeWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
                }
            }))
        }
    }

    private func scheduleTimer(after delay: TimeInterval? = nil) {
        guard enabled, !isSystemAsleep else { return }
        timer?.invalidate()
        let interval = delay ?? refreshInterval
        let tick = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.timer = nil
                self.scheduleTimer(after: self.refreshInterval)
                self.refresh()
            }
        }
        tick.tolerance = min(max(10, interval * 0.15), 90)
        RunLoop.main.add(tick, forMode: .common)
        timer = tick
    }

    func configure(enabled: Bool) {
        if enabled, self.enabled, timer != nil { return }
        self.enabled = enabled
        timer?.invalidate()
        timer = nil
        wakeResumeWork?.cancel()
        wakeResumeWork = nil
        if !enabled {
            timeout?.cancel()
            window?.orderOut(nil)
            unloadWebView(force: true)
            return
        }
        installPowerObserversIfNeeded()
        if snapshot == nil, let data = try? Data(contentsOf: cacheURL), data.count <= 65_536 {
            snapshot = try? JSONDecoder().decode(DoubaoWorkQuota.self, from: data)
        }
        if snapshot?.status == "login_required" {
            return
        }
        let interval = refreshInterval
        if snapshot?.status == "connected",
           let updated = snapshot?.updated {
            let age = Int(Date().timeIntervalSince1970) - updated
            if age >= 0 && Double(age) < interval {
                // 冷启动时本地快照仍在有效期内：延后到剩余有效期再碰 WebKit，不无故拉起 Networking XPC。
                scheduleTimer(after: max(15, interval - Double(age)))
                return
            }
        }
        scheduleTimer(after: interval)
        refresh()
    }

    func connect() {
        pauseReasons.removeAll()
        UserDefaults.standard.set(true, forKey: Self.defaultsKey)
        guard SyncManager.setDoubaoWorkQuotaEnabled(true), makeWebView() else { return }
        if !enabled { configure(enabled: true) }
        if window == nil, let webView {
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 760),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false)
            panel.title = L("连接豆包工作额度")
            panel.minSize = NSSize(width: 600, height: 560)
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            let content = NSView()
            let note = NSTextField(wrappingLabelWithString: L("额度连接为试验功能，登录兼容性仍在验证。") + "\n" + L("请在豆包官网完成登录。登录状态在 Tokei 中保留，后续静默刷新；不会读取其他应用的登录凭据。"))
            note.font = .systemFont(ofSize: 12)
            note.textColor = .secondaryLabelColor
            let status = NSTextField(labelWithString: L("登录后点击“读取额度”"))
            status.font = .systemFont(ofSize: 11)
            status.textColor = .secondaryLabelColor
            statusLabel = status
            let button = NSButton(title: L("读取额度"), target: self, action: #selector(manualRefresh))
            let row = NSStackView(views: [status, button])
            row.orientation = .horizontal
            row.distribution = .fill
            let header = NSStackView(views: [note, row])
            header.orientation = .vertical
            header.alignment = .leading
            header.spacing = 8
            for view in [header, webView] {
                view.translatesAutoresizingMaskIntoConstraints = false
                content.addSubview(view)
            }
            NSLayoutConstraint.activate([
                header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
                header.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
                header.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
                webView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
                webView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                webView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            ])
            panel.contentView = content
            panel.center()
            window = panel
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if webView?.url == nil { loadQuotaPage() }
    }

    @objc private func manualRefresh() { loadQuotaPage() }

    /// 后台静默刷新：先看 Tokei 自己保存的豆包登录项还在不在。不在就直接标「登录已过期」并停掉定时器，
    /// 不再每 5 分钟打开一次页面空等 45 秒（2026-11 的实际情况：登录 11-06 过期，界面却一直写「等下一次读数」）。
    private func refresh() {
        guard enabled, !isSystemAsleep, window?.isVisible != true, window?.isMiniaturized != true else { return }
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [weak self] cookies in
            MainActor.assumeIsolated {
                guard let self, self.enabled, !self.isSystemAsleep,
                      self.window?.isVisible != true, self.window?.isMiniaturized != true else { return }
                guard Self.hasLoginCookie(cookies) else {
                    self.markLoginRequired()
                    return
                }
                guard self.makeWebView() else { return }
                self.loadQuotaPage()
            }
        }
    }

    /// 只看名字和有效期，不读值。豆包官网登录后会有 sessionid / sid_tt 一类会话 cookie。
    nonisolated static func hasLoginCookie(_ cookies: [HTTPCookie], now: Date = Date()) -> Bool {
        let names: Set<String> = ["sessionid", "sessionid_ss", "sid_tt", "sid_guard"]
        return cookies.contains { cookie in
            let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
            return (domain == "doubao.com" || domain.hasSuffix(".doubao.com")) && names.contains(cookie.name)
                && (cookie.expiresDate.map { $0 > now } ?? true)
        }
    }

    /// 登录失效：保留上次读到的窗口和额度包（界面写「某日的读数」），状态改成 login_required，停止后台刷新。
    private func markLoginRequired() {
        timeout?.cancel()
        timer?.invalidate()
        timer = nil
        var value = snapshot ?? DoubaoWorkQuota(status: "login_required")
        value.status = "login_required"
        snapshot = value
        save(value)
        statusLabel?.stringValue = L("尚未读取到额度，请确认登录后点击“读取额度”")
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.unloadWebView() }
        }
    }

    /// 后台静默刷新读完（或失败、超时）就把页面整个卸掉：豆包官网的脚本会一直跑，常驻约 0.9% CPU。
    /// 登录态在 websiteDataStore.default() 里，销毁页面不影响。「连接」窗口可见或最小化时不卸（登录要用）。
    private func unloadWebView(force: Bool = false) {
        timeout?.cancel()
        guard let view = webView else { return }
        if !force, (window?.isVisible == true || window?.isMiniaturized == true) { return }
        view.stopLoading()
        view.navigationDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "tokeiDoubaoQuota")
        view.configuration.userContentController.removeAllUserScripts()
        view.loadHTMLString("", baseURL: nil)
        view.removeFromSuperview()
        webView = nil
        if window?.isVisible != true && window?.isMiniaturized != true {
            window?.delegate = nil
            window?.contentView = nil
            window = nil
            statusLabel = nil
        }
    }

    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.window?.isVisible != true, self.window?.isMiniaturized != true else { return }
                self.unloadWebView(force: true)
            }
        }
    }

    private func makeWebView() -> Bool {
        if webView != nil { return true }
        let bundled = Bundle.main.url(forResource: "doubaowork-quota", withExtension: "js")
        let development = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("doubaowork-quota.js")
        let url = bundled ?? (Bundle.main.bundleURL.pathExtension == "app" ? nil : development)
        guard let url, let script = try? String(contentsOf: url, encoding: .utf8) else {
            unavailable()
            return false
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(self, name: "tokeiDoubaoQuota")
        configuration.userContentController.addUserScript(WKUserScript(
            source: script.replacingOccurrences(of: "__TOKEI_DOUBAO_NONCE__", with: nonce),
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 780, height: 650),
            configuration: configuration)
        view.navigationDelegate = self
        webView = view
        return true
    }

    private func loadQuotaPage() {
        guard enabled, let webView else { return }
        timeout?.cancel()
        received = false
        statusLabel?.stringValue = L("正在读取官方额度…")
        webView.load(URLRequest(url: Self.endpoint, cachePolicy: .reloadIgnoringLocalCacheData,
                               timeoutInterval: 30))
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.enabled, !self.received else { return }
                self.unavailable()
            }
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 45, execute: work)
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard enabled, message.name == "tokeiDoubaoQuota", message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.protocol == "https",
              ["www.doubao.com", "doubao.com"].contains(message.frameInfo.securityOrigin.host),
              let body = message.body as? [String: Any], body["nonce"] as? String == nonce,
              let value = body["snapshot"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: value), data.count <= 65_536,
              var quota = try? JSONDecoder().decode(DoubaoWorkQuota.self, from: data) else { return }
        if quota.status == "login_required" {
            received = true
            markLoginRequired()
            return
        }
        guard quota.status == "connected" else { return }
        quota.updated = Int(Date().timeIntervalSince1970)
        received = true
        timeout?.cancel()
        snapshot = quota
        save(quota)
        scheduleTimer(after: refreshInterval)
        statusLabel?.stringValue = L("已连接，后续每 5 分钟静默刷新")
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.unloadWebView() }
        }
    }

    private func unavailable() {
        guard enabled else { return }
        timeout?.cancel()
        var value = snapshot ?? DoubaoWorkQuota(status: "unavailable")
        value.status = "unavailable"
        snapshot = value
        save(value)
        statusLabel?.stringValue = L("尚未读取到额度，请确认登录后点击“读取额度”")
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.unloadWebView() }
        }
    }

    private func save(_ quota: DoubaoWorkQuota) {
        guard let data = try? JSONEncoder().encode(quota) else { return }
        do {
            try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(),
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: cacheURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheURL.path)
            NotificationCenter.default.post(name: Self.changed, object: nil)
        } catch { /* A failed local write never opens a login or permission dialog. */ }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!,
                 withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { unavailable() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { unavailable() }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        unavailable()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let scheme = navigationAction.request.url?.scheme?.lowercased()
        decisionHandler(scheme == "https" || scheme == "about" ? .allow : .cancel)
    }
}
