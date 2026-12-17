import SwiftUI
import AppKit
import TokeiUpdateSecurity

extension PanelRoot {
    /// 把面板此刻显示的这一页复制成图（页面内容直接取自面板，见 `PageShareImage`）。
    func copyPageImage() {
        guard let host = store.snapshotHost, !store.captureMode, !copyFeedback else { return }
        let pageLabel: String = {
            switch mode {
            case .cards: return sel.label
            case .quotaHistory: return L("额度")
            case .dashboard: return L("用量")
            case .news: return newsSection == .hot ? L("热点") : L("日报")
            case .accounts: return L("账号")
            case .projects: return L("项目")
            case .tools: return L("小工具")
            case .settings: return L("设置")
            }
        }()
        let context = PageShareImage.Context(
            tint: backdropTint,
            label: pageLabel,
            footer: [L("Tokei · 知度"), UsageDigestBuilder.updatedCaption(store.lastUpdated)]
                .compactMap { $0 }.joined(separator: " · "))
        // 先把对勾画出来，再截图：截图（逐屏 3 倍重绘页面）要占住主线程几百毫秒，
        // 原来是截完才换对勾，点下去像没反应、要等一两秒（2026-11-25 用户反馈）。
        // 等两帧让对勾先提交到屏幕；失败再换回相机。
        copiedToolID = nil
        copyFeedback = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) {
            PageShareImage.copy(host: host, store: store, context: context) { ok in
                guard ok else { copyFeedback = false; return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                    copyFeedback = false
                }
            }
        }
    }

    /// 复制单张工具卡：从面板上原样截下这张卡（见 `PageShareImage.copyCard`），和「复制本页图」同一套画法。
    func copySingleToolImage(id: String, range: TimeSpan? = nil) {
        // 只拦这张卡自己正显示对勾的那 1.6 秒；换一张卡可以马上再复制。
        guard let host = store.snapshotHost, !store.captureMode, copiedToolID != id else { return }
        let context = PageShareImage.Context(
            tint: backdropTint,
            label: (range ?? sel).label,
            footer: [L("Tokei · 知度"), UsageDigestBuilder.updatedCaption(store.lastUpdated)]
                .compactMap { $0 }.joined(separator: " · "))
        // 和整页图一样先把对勾画出来再截，点下去立刻有反应；失败换回相机。
        copyFeedback = false
        copiedToolID = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) {
            PageShareImage.copyCard(id: id, host: host, store: store, context: context) { ok in
                guard ok else { if copiedToolID == id { copiedToolID = nil }; return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                    if copiedToolID == id { copiedToolID = nil }
                }
            }
        }
    }

    func loadProviderSettings() {
        guard !RenderMode.offscreen else { return }
        sub2APIBaseURL = SyncManager.providerSetting("sub2api_base_url") ?? ""
        zaiRegion = SyncManager.providerSetting("zai_region") ?? "global"
        sub2APIKeyStored = ProviderCredentialStore.token(for: .sub2api) != nil
        zaiKeyStored = ProviderCredentialStore.token(for: .zai) != nil
        miniMaxKeyStored = ProviderCredentialStore.token(for: .minimax) != nil
    }

    func saveProviderSettings() {
        let baseURL = sub2APIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard baseURL.isEmpty || Self.validSub2APIBaseURL(baseURL) else {
            providerSettingsResult = L("Sub2API URL 仅支持 HTTPS 或本机 HTTP")
            return
        }
        let savedURL = SyncManager.setProviderSetting(
            baseURL.isEmpty ? nil : baseURL,
            forKey: "sub2api_base_url"
        )
        let savedRegion = SyncManager.setProviderSetting(zaiRegion, forKey: "zai_region")
        let savedSub2APIKey = sub2APIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || ProviderCredentialStore.setToken(sub2APIKey, for: .sub2api)
        let savedZaiKey = zaiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || ProviderCredentialStore.setToken(zaiKey, for: .zai)
        let savedMiniMaxKey = miniMaxKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || ProviderCredentialStore.setToken(miniMaxKey, for: .minimax)
        guard savedURL, savedRegion, savedSub2APIKey, savedZaiKey, savedMiniMaxKey else {
            providerSettingsResult = L("保存失败")
            return
        }
        sub2APIKey = ""
        zaiKey = ""
        miniMaxKey = ""
        loadProviderSettings()
        Self.setProviderQuotaEnabled("minimax", showMiniMax && miniMaxKeyStored)
        providerSettingsResult = L("已保存")
        store.refresh()
    }

    func clearProviderToken(_ provider: ProviderSecret) {
        guard ProviderCredentialStore.setToken("", for: provider) else {
            providerSettingsResult = L("清除失败")
            return
        }
        loadProviderSettings()
        if provider == .minimax {
            Self.setProviderQuotaEnabled("minimax", false)
        }
        providerSettingsResult = L("已清除")
        store.refresh()
    }

    func authorizeZedQuota() {
        guard !zedAuthorizing, let executable = Bundle.main.executableURL else { return }
        zedAuthorizing = true
        zedAuthorizationResult = ""
        DispatchQueue.global(qos: .userInitiated).async {
            func run(_ argument: String) -> Bool {
                SubprocessRunner.run(
                    executableURL: executable,
                    arguments: [argument],
                    timeout: 120,
                    discardOutput: true
                ).succeeded
            }
            let interactiveSucceeded = run("--zed-authorize")
            let persistentSucceeded = interactiveSucceeded && run("--zed-verify")
            DispatchQueue.main.async {
                zedAuthorizing = false
                if persistentSucceeded {
                    ProviderCredentialStore.invalidateOverridesCache()
                    zedAuthorizationResult = L("授权成功，正在刷新 Zed 额度")
                    store.refresh()
                } else if interactiveSucceeded {
                    zedAuthorizationResult = L("仅允许了本次读取，请重新授权并选择「始终允许」")
                } else {
                    zedAuthorizationResult = L("未授权，或 Zed 尚未登录")
                }
            }
        }
    }

    static func validSub2APIBaseURL(_ value: String) -> Bool {
        guard let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return false }
        if scheme == "https" { return true }
        guard scheme == "http" else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }


    func authorizeGrokBotQuota() {
        guard !grokBotAuthorizing else { return }
        guard let executable = GrokBotHelperManager.installIfNeeded() else {
            grokBotAuthorizationResult = L("授权助手不可用，请重新安装 Tokei")
            return
        }
        grokBotAuthorizing = true
        grokBotAuthorizationResult = ""
        DispatchQueue.global(qos: .userInitiated).async {
            func run(_ argument: String) -> Bool {
                SubprocessRunner.run(
                    executableURL: executable,
                    arguments: [argument],
                    timeout: 120,
                    discardOutput: true
                ).succeeded
            }
            let interactiveSucceeded = run("--grok-bot-authorize")
            let persistentSucceeded = interactiveSucceeded && run("--grok-bot-verify")
            DispatchQueue.main.async {
                grokBotAuthorizing = false
                if persistentSucceeded {
                    grokBotAuthorizationResult = L("授权成功，可在 Grok Bot 卡片查看")
                    store.refresh()
                } else if interactiveSucceeded {
                    grokBotAuthorizationResult = L("仅允许了本次读取，请重新授权并选择「始终允许」")
                } else {
                    grokBotAuthorizationResult = L("未授权，或 Grok Bot 尚未登录")
                }
            }
        }
    }

    /// 启动时把 UI 开关(showQoderIde)的当前值落盘到 config.json。
    /// 修复:showQoder 默认开启,但 .onChange 不会在启动时触发,
    /// 导致 qoder_ide_enabled 从未写入、Python 端一直不采集 Qoder IDE 数据。
    static func syncQoderIdeConfigOnLaunch() {
        let enabled = UserDefaults.standard.object(forKey: "showQoderIde") as? Bool ?? true
        setQoderIdeEnabled(enabled)
    }

    /// 启动时同步 Grok 实时额度开关（默认关）。
    static func syncGrokLiveQuotaConfigOnLaunch() {
        let enabled = UserDefaults.standard.object(forKey: "grokLiveQuotaEnabled") as? Bool ?? false
        setGrokLiveQuotaEnabled(enabled)
    }

    /// 启动时同步千问办公额度开关（默认关）。
    static func syncQwenWorkQuotaConfigOnLaunch() {
        let enabled = UserDefaults.standard.object(forKey: "qwenWorkQuotaEnabled") as? Bool ?? false
        setQwenWorkQuotaEnabled(enabled)
    }

    /// 新 Provider 默认关闭；Antigravity 跟随现有 Gemini / Antigravity 卡片开关。
    static func syncProviderQuotaConfigOnLaunch() {
        let defaults = UserDefaults.standard
        // OpenCode Go 以配置文件里明确写下的同意为准（采集器只认 JSON 里的 true），反向同步到界面开关。
        defaults.set(ProviderCredentialStore.openCodeGoQuotaEnabled, forKey: "openCodeGoQuotaEnabled")
        let settings: [(String, String, Bool)] = [
            ("antigravity", "showGemini", true),
            ("devin", "showDevin", true),
            ("cursor", "showCursor", false),
            ("grok_bot", "grokBotQuotaEnabled", false),
            ("zed", "showZed", false),
            ("sub2api", "showSub2API", false),
            ("zai", "showZai", false),
        ]
        for (provider, key, fallback) in settings {
            let enabled = defaults.object(forKey: key) as? Bool ?? fallback
            setProviderQuotaEnabled(provider, enabled)
        }
        // MiniMax 额度要联网：卡片开着且用户填过 Key 才查。
        let miniMaxShown = defaults.object(forKey: "showMiniMax") as? Bool ?? true
        setProviderQuotaEnabled(
            "minimax", miniMaxShown && ProviderCredentialStore.token(for: .minimax) != nil)
    }


    func runDataProtection(_ operation: @escaping (LedgerBackupService) throws -> String) {
        guard !RenderMode.offscreen, !dataProtectionBusy else { return }
        dataProtectionBusy = true
        let home = FileManager.default.homeDirectoryForCurrentUser
        DispatchQueue.global(qos: .utility).async {
            let message: String
            do { message = try operation(LedgerBackupService(home: home)) }
            catch LedgerBackupError.changed { message = L("数据已变化，请重新预览后再恢复") }
            catch LedgerBackupError.busy { message = L("数据正在使用，请稍后重试") }
            catch LedgerBackupError.unfinished { message = L("上次恢复未完成，请重新选择有效备份并确认恢复；原始文件保护副本已保留。") }
            catch { message = L("操作未完成，原始数据或保护副本已保留。请检查文件、版本和保存位置。") }
            DispatchQueue.main.async { dataProtectionBusy = false; dataProtectionResult = message }
        }
    }

    func chooseLedgerFolder(title: String) -> URL? {
        guard !RenderMode.offscreen else { return nil }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
        panel.message = title
        if !ledgerBackupFolder.isEmpty { panel.directoryURL = URL(fileURLWithPath: ledgerBackupFolder) }
        return panel.runModal() == .OK ? panel.url : nil
    }

    func chooseLedgerBackup() {
        guard let parent = chooseLedgerFolder(title: L("选择本地备份保存位置")) else { return }
        runDataProtection { service in
            _ = try service.backup(to: parent)
            DispatchQueue.main.async { ledgerBackupFolder = parent.path; ledgerBackupAt = Date().timeIntervalSince1970 }
            return L("备份已保存 · 哈希校验通过")
        }
    }

    func chooseLedgerRestore() {
        guard let source = chooseLedgerFolder(title: L("选择一个 Tokei 备份版本文件夹")), !dataProtectionBusy else { return }
        dataProtectionBusy = true
        let service = LedgerBackupService(home: FileManager.default.homeDirectoryForCurrentUser)
        DispatchQueue.global(qos: .utility).async {
            do {
                let preview = try service.preview(source)
                DispatchQueue.main.async {
                    dataProtectionBusy = false
                    let alert = NSAlert(); alert.alertStyle = .warning
                    alert.messageText = L("确认恢复这份备份？")
                    let summary = preview.backup
                    let current = preview.current.map { L("当前：%@ 条日记录", $0.days) } ?? L("当前文件缺失或异常")
                    alert.informativeText = current + "\n" + L("备份：%@ 至 %@ · %@ 条日记录 · %@ 个额度点", summary.first ?? "—", summary.last ?? "—", summary.days, summary.historyPoints)
                        + "\n\n" + L("将替换本机用量账本及备份中包含的额度轨迹。恢复前会先保留当前文件；此操作不会修改凭据或同步设置。")
                    alert.addButton(withTitle: L("取消")); alert.addButton(withTitle: L("恢复"))
                    guard alert.runModal() == .alertSecondButtonReturn else { return }
                    runDataProtection { service in
                        _ = try service.restore(preview)
                        DispatchQueue.main.async {
                            store.quotaHistory.reloadFromDisk()
                            store.quotaAlerts.resetBaselines()
                            store.refresh()
                            DashboardRepository.shared.load(.all, force: true)
                            store.loadQuotaDetail()
                        }
                        return L("恢复已完成 · 原始文件保护副本已保留")
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    dataProtectionBusy = false
                    dataProtectionResult = L("备份校验失败，未修改当前数据")
                }
            }
        }
    }


    static func validSyncDeviceID(_ value: String) -> String? {
        let normalized = SyncManager.normalizedDeviceID(value)
        guard !normalized.isEmpty,
              normalized != ".",
              normalized != "..",
              normalized.count <= 128,
              !normalized.unicodeScalars.contains(where: {
                  $0.value < 32 || $0.value == 47 || $0.value == 92 || $0.value == 0
              }) else {
            return nil
        }
        return normalized
    }

    @discardableResult
    func setupSync() -> Bool {
        if let cfg = SyncManager.loadConfig(),
           let persistedID = Self.validSyncDeviceID(cfg.device_id) {
            configuredDeviceID = persistedID
            deviceName = persistedID
            store.syncManager.config = cfg
            return saveSync()
        }
        if deviceName.isEmpty {
            var buf = [CChar](repeating: 0, count: 256)
            gethostname(&buf, buf.count)
            let raw = String(cString: buf)
            deviceName = raw.components(separatedBy: ".").first ?? "mac"
        }
        return false
    }

    @discardableResult
    func saveSync() -> Bool {
        let priorLockedID = configuredDeviceID
        let persistedID = SyncManager.loadConfig().flatMap {
            Self.validSyncDeviceID($0.device_id)
        }
        if let persistedID {
            configuredDeviceID = persistedID
            deviceName = persistedID
        }
        guard let effectiveDeviceID = persistedID
                ?? priorLockedID
                ?? Self.validSyncDeviceID(deviceName) else {
            if let priorLockedID { deviceName = priorLockedID }
            store.syncSucceeded = false
            store.syncStatus = L("设备名不合法")
            store.syncDetail = L("设备名不能为空，且不能包含斜杠或控制字符")
            return false
        }
        let interval = SyncManager.normalizedSyncInterval(syncInterval)
        syncInterval = interval
        let cfg = SyncConfig(device_id: effectiveDeviceID, sync_dir: syncDir,
                             auto_sync: autoSync, sync_interval: interval)
        if store.syncManager.saveConfig(cfg) {
            configuredDeviceID = effectiveDeviceID
            deviceName = effectiveDeviceID
            return true
        } else {
            let fallbackID = SyncManager.loadConfig().flatMap {
                Self.validSyncDeviceID($0.device_id)
            } ?? persistedID ?? priorLockedID
            if let fallbackID {
                configuredDeviceID = fallbackID
                deviceName = fallbackID
            }
            store.syncSucceeded = false
            store.syncStatus = L("同步配置保存失败")
            store.syncDetail = SyncManager.configPath.path
            return false
        }
    }

    func runPriceUpdate(_ flag: String, _ msg: String) {
        priceUpdating = true
        priceResult = msg
        DispatchQueue.global(qos: .utility).async {
            let result = UsageFeedLoader.runScriptRaw(args: [flag], timeout: 60)
            let output = result.stdout
            let data = Data(output.utf8)
            DispatchQueue.main.async {
                priceUpdating = false
                if result.timedOut {
                    priceResult = L("更新超时")
                    return
                }
                if flag == "--update-unknown",
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let count = json["count"] as? Int {
                    priceResult = count > 0 ? L("补全 %@ 个模型", count) : L("所有模型已匹配 ✓")
                } else {
                    // 采集器用中文一行一句汇报，逐行翻译成界面语言。
                    priceResult = Lingo.trimmedReportLines(output)
                }
                store.refresh()
            }
        }
    }

    var debugButtonTitle: String {
        if debugRunning { return L("检查中…") }
        return debugOutput.isEmpty ? L("运行诊断") : L("收起诊断")
    }

    func toggleDiagnostics() {
        if !debugRunning && !debugOutput.isEmpty {
            withAnimation(Motion.disclose(opening: false)) {
                debugOutput = ""
                debugExpanded = false
            }
            return
        }
        runDiagnostics()
    }

    func runDiagnostics() {
        debugRunning = true
        debugOutput = "running..."
        debugExpanded = false
        DispatchQueue.global(qos: .utility).async {
            let result = UsageFeedLoader.runScriptRaw(args: ["--json", "--no-sync-snapshot"], timeout: 8)
            let report = Self.formatDiagnostics(result)
            DispatchQueue.main.async {
                debugRunning = false
                debugOutput = report
            }
        }
    }

    static func formatDiagnostics(_ result: UsageFeedLoader.CollectorRun) -> String {
        let fm = FileManager.default
        let script = UsageFeedLoader.collectorEntry
        let exists = fm.fileExists(atPath: script)
        let size = ((try? fm.attributesOfItem(atPath: script)[.size] as? NSNumber)?.intValue) ?? 0
        var lines = [
            "script: \(script)",
            "exists: \(exists) size: \(size)B",
            String(format: "exit: %d timeout: %@ elapsed: %.2fs",
                   result.exitCode, result.timedOut ? "yes" : "no", result.elapsed),
            "stdout: \(result.stdout.count)B stderr: \(result.stderr.count)B",
        ]

        if let data = result.stdout.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let tools = ["claude", "codex", "gemini", "antigravity", "cursor", "zed",
                         "sub2api", "zai", "grok", "grok_bot", "doubaowork", "qoder", "qoderwork", "qodercli",
                         "qodercli_cn", "hermes",
                         "zcode", "mimocode", "openclaw", "pi", "workbuddy", "workbuddy_ai",
                         "codebuddy",
                         "deepseek_harness",
                         "opencode", "qwencode", "qwenwork", "kimicode", "musecode", "cmdcode", "copilot", "prime_agent",
                         "devin", "minimax"]
                .filter { json[$0] != nil }
                .joined(separator: ",")
            lines.append("json: ok tools: \(tools)")
            if let pricing = json["_pricing"] as? [String: Any] {
                lines.append("pricing: \(pricing["count"] ?? "?") \(pricing["updated_at"] ?? "")")
            }
            if let errors = json["_errors"] as? [String: Any], !errors.isEmpty {
                lines.append("errors:")
                for key in errors.keys.sorted() {
                    lines.append("- \(key): \(errors[key] ?? "")")
                }
            } else {
                lines.append("errors: none")
            }
        } else if !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("json: invalid")
            lines.append(result.stdout.prefix(600).description)
        }

        if !result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("stderr:")
            lines.append(result.stderr.prefix(600).description)
        }
        return lines.joined(separator: "\n")
    }

    static var buildVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "TokeiBuildDate") as? String ?? L("未打包")
    }

    static var skillPath: String {
        "\(SyncSetupService.publicRawBase)/skills/tokei-setup.md"
    }

    static func gitRemoteUrl(_ dir: String) -> String {
        SyncSetupService.gitRemoteUrl(dir)
    }

    func linuxSetupCommand(remote: String) -> String {
        SyncSetupService.linuxSetupCommand(remote: remote)
    }

    func copyBlock(_ text: String) -> some View {
        HStack(alignment: .top) {
            Text(text)
                .font(.num(Theme.fontSize(8)))
                .foregroundStyle(Theme.tSecondary)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.primary.opacity(0.04)))
    }

    func pickSyncDir() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = L("选择同步目录")
        if panel.runModal() == .OK, let url = panel.url {
            syncDir = url.path
            saveSync()
        }
    }
}
