import Foundation
import TokeiUpdateSecurity

/// Antigravity（agy 命令行）适配器：实现通用 `WakeProvider` 协议。
/// - 两个目标：Gemini 模型、Claude · GPT 模型，各有独立的 5h 窗口、开关和状态；
/// - 额度由本通道主动读 `agy usage --json`（只读、不耗额度、秒回），所以到点先读再决定唤不唤；
/// - 唤醒用该组最便宜的模型发一句话，工作目录固定为 `tokei-agy-wake`（采集器据此不计入统计），
///   发完立刻删掉这条会话，再读一次额度确认窗口已开始计时。
final class AntigravityWakeProvider: WakeProvider {
    let toolId = AntigravityWake.toolId
    let displayName = "Antigravity"
    let supportsBackgroundQuota = true
    let readsQuotaForFree = true
    let missingBinaryMessage = L("没有找到 agy 命令行程序，请先安装 Antigravity 命令行。")

    private let root: URL
    private let workDirectory: URL
    private let usageLock = NSLock()
    /// 同一轮里验登录和读额度共用一次 `agy usage` 的输出（两个目标在同一个串行队列上依次跑）。
    private var lastUsage: (at: Int, output: WakeProcessRunner.Output?)?
    /// 最近一次读额度成功时账号里有的模型组；没有的那组不显示、不唤醒（nil = 还没读到过，两组都先列出）。
    private var knownGroups: (at: Int, groups: Set<AntigravityWakeGroup>)?
    /// 记下的分组过这么久失效，两组重新列出、重新读（账号开通了新组、或某次读数临时缺组都能自己恢复）。
    private static let knownGroupsLifetime = 6 * 3600

    init(root: URL = TokeiPaths.autoWakeRoot()) {
        self.root = root
        self.workDirectory = root.appendingPathComponent(AntigravityWake.workDirectoryName, isDirectory: true)
    }

    static var appDataDirectory: String {
        TokeiPaths.homeDirectory().appendingPathComponent(".gemini/antigravity-cli").path
    }

    // MARK: - WakeProvider

    func locateBinary() -> String? {
        WakeProcessRunner.locate("agy", override: nil, extra: [])
    }

    func discoverTargets() -> [WakeTargetDescriptor] {
        usageLock.lock()
        let known = knownGroups
        usageLock.unlock()
        let fresh = known.flatMap { Self.now() - $0.at < Self.knownGroupsLifetime ? $0.groups : nil }
        return AntigravityWakeGroup.allCases.enumerated().compactMap { index, group in
            if let fresh, !fresh.contains(group) { return nil }
            return WakeTargetDescriptor(
                id: group.targetID,
                displayOrder: index + 1,
                configDir: Self.appDataDirectory,
                defaultLabel: L(group.label)
            )
        }
    }

    /// agy 的登录凭据不在固定文件里；用过 agy 命令行就算「本机有登录」，真假由 `agy usage` 判断。
    func hasLocalLogin(target: WakeTargetDescriptor) -> Bool {
        FileManager.default.fileExists(atPath: Self.appDataDirectory)
    }

    func credentialFilePaths(for target: WakeTargetDescriptor) -> [String] { [] }

    func watchedAuthDirectories() -> [String] { [] }

    func desktopCovers(target: WakeTargetDescriptor, state: WakeTargetState, now: Int) -> Bool { false }

    /// 读额度不花钱，到点直接读，不需要靠本机活动来决定要不要读。
    func hasRecentLocalActivity(after epoch: Int) -> Bool { false }

    func knownWeekFullUntil(target: WakeTargetDescriptor, state: WakeTargetState, now: Int) -> Int? { nil }

    func probeAuth(target: WakeTargetDescriptor, binary: String) -> WakeAuthProbeResult {
        let output = usageOutput(binary: binary, now: Self.now(), reuse: true)
        return AntigravityWake.parseAuth(status: output?.status, text: output?.text ?? "")
    }

    func probeQuota(target: WakeTargetDescriptor, binary: String, now: Int) -> WakeQuotaReading? {
        guard let group = AntigravityWakeGroup.from(target.id) else { return nil }
        guard let output = usageOutput(binary: binary, now: now, reuse: true) else { return nil }
        return AntigravityWake.parseUsage(status: output.status, text: output.text, group: group, now: now)
    }

    func executeWake(target: WakeTargetDescriptor, binary: String, now: Int) -> WakeExecutionOutcome {
        guard let group = AntigravityWakeGroup.from(target.id) else {
            return .failed(reason: "未知的 Antigravity 唤醒目标")
        }
        let output = WakeProcessRunner.run(
            executable: binary,
            arguments: AntigravityWake.wakeArguments(for: group),
            environment: ProcessInfo.processInfo.environment,
            workingDirectory: workDirectory,
            timeout: WakeProcessRunner.defaultTimeout
        )
        let text = output?.text ?? ""
        if let conversation = AntigravityWake.conversationId(in: text) {
            _ = WakeProcessRunner.run(
                executable: binary,
                arguments: AntigravityWake.cleanArguments(conversationId: conversation),
                environment: ProcessInfo.processInfo.environment,
                workingDirectory: workDirectory,
                timeout: 20
            )
        }
        let first = readAfterWake(binary: binary, group: group)
        let outcome = AntigravityWake.parseWake(status: output?.status, text: text, weekReset: first?.reading.weekReset)
        guard case .ok = outcome, let first, first.reading.recognized else { return outcome }
        if first.reading.sessionReset != nil {
            return .ok(reading: first.reading, estimatedReset: nil, confirmMethod: "agy-reply")
        }
        // 看着还像「没开」：可能是用量太小剩余仍显示 100%，也可能后端晚几秒才记上。
        // 隔一分多钟再读：重置时间没跟着挪就是真开了；还是「没开」就算失败（走退避和连续失败提醒），
        // 不然会按「现在 + 5 小时」记成进行中，过一阵读到空闲又唤醒，一直白花额度。
        // 只占 Antigravity 自己的串行队列，不影响其他工具和界面。
        Thread.sleep(forTimeInterval: TimeInterval(AntigravityWake.confirmReadGap))
        guard let second = readAfterWake(binary: binary, group: group), second.reading.recognized else { return outcome }
        if second.reading.sessionReset != nil {
            return .ok(reading: second.reading, estimatedReset: nil, confirmMethod: "agy-reply")
        }
        if let reset = AntigravityWake.startedBetweenReads(
            first: first.text, firstAt: first.at, second: second.text, secondAt: second.at, group: group
        ) {
            var reading = second.reading
            reading.sessionReset = reset
            return .ok(reading: reading, estimatedReset: reset, confirmMethod: "agy-reset-fixed")
        }
        return .failed(reason: "消息发出去了，但这组的 5 小时窗口没开始计时")
    }

    func applyExternalQuota(_ quota: WakeExternalQuota, into state: inout WakeTargetState, now: Int) -> WakeNotificationEvent? {
        nil
    }

    /// 刚唤醒过（额度变了）就让面板重读一次，账号卡上的 5h 窗口跟着更新；平时的定时读数不打扰采集器。
    func didObserveReading(target: WakeTargetDescriptor, state: WakeTargetState, reading: WakeQuotaReading, now: Int) -> Bool {
        guard let wakeAt = state.lastWakeAt else { return false }
        return now - wakeAt < 120
    }

    func openLoginTerminal(target: WakeTargetDescriptor, emailHint: String?) {
        guard let agy = locateBinary() else { return }
        let quotedDir = ShellEscaping.singleQuoted((agy as NSString).deletingLastPathComponent)
        let quotedAgy = ShellEscaping.singleQuoted(agy)
        let script = """
        #!/bin/zsh
        clear
        echo "Antigravity 命令行登录（Tokei 自动唤醒与实时额度共用此登录）"
        echo "按提示用 Google 账号登录，看到可以输入的对话框后按 Ctrl+C 退出这个窗口，Tokei 会自动恢复。"
        echo
        export PATH=\(quotedDir):/usr/local/bin:/opt/homebrew/bin:$PATH
        \(quotedAgy)
        """
        WakeRuntimeSupport.openLoginCommand(named: "login-antigravity.command", in: root, script: script)
    }

    func loadLegacyStates() -> [WakeTargetID: WakeTargetState] { [:] }

    // MARK: - 私有

    private func readAfterWake(binary: String, group: AntigravityWakeGroup) -> (reading: WakeQuotaReading, text: String, at: Int)? {
        let at = Self.now()
        return usageOutput(binary: binary, now: at, reuse: false).map {
            (AntigravityWake.parseUsage(status: $0.status, text: $0.text, group: group, now: at), $0.text, at)
        }
    }

    private func usageOutput(binary: String, now: Int, reuse: Bool) -> WakeProcessRunner.Output? {
        usageLock.lock()
        if reuse, let cached = lastUsage, now - cached.at < 30 {
            usageLock.unlock()
            return cached.output
        }
        usageLock.unlock()
        let output = WakeProcessRunner.run(
            executable: binary,
            arguments: AntigravityWake.usageArguments,
            environment: ProcessInfo.processInfo.environment,
            workingDirectory: workDirectory,
            timeout: 20
        )
        usageLock.lock()
        lastUsage = (now, output)
        // 读出空集合多半是返回格式变了，不能据此把两组都藏掉（藏掉就没人再读，回不来）。
        if let groups = AntigravityWake.availableGroups(status: output?.status, text: output?.text ?? ""), !groups.isEmpty {
            knownGroups = (now, groups)
        }
        usageLock.unlock()
        return output
    }

    private static func now() -> Int { Int(Date().timeIntervalSince1970) }
}
