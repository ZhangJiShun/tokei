import AppKit
import ApplicationServices
import Foundation
import SwiftUI

// 「账号」页：Claude 桌面版按账号分开存会话列表与本地登录态。
// - 一键换号：优雅退出 Claude（遇远程会话确认弹窗自动点「退出」）→ 备份并补齐会话 → 保存当前账号快照 → 还原目标账号登录态 → 重新打开。
// - 首次录入 / 重新录入：全程不点「退出登录」（不触发 `/logout`），只清本地登录文件打开登录页，登完保存切片后以后即可 6 秒热切。
// - 只同步会话：保留原功能，仅调用 App 包自带的 sync-claude-sessions 补齐会话。

struct ClaudeSwitchTarget: Equatable {
    var number: Int
    var org: String
    var email: String?
}

@MainActor
final class AccountSync: ObservableObject {
    static let shared = AccountSync()

    enum RunMode: Equatable {
        case switchAccount(targetNumber: Int)
        case syncOnly
        case prepareCapture(targetNumber: Int)
        case finishCapture(targetNumber: Int)
        case restoreAfterCancel
    }

    enum Phase: Equatable {
        case idle
        case running(mode: RunMode, step: Int, waitingQuitConfirm: Bool)
        case awaitingLogin(
            targetNumber: Int,
            targetOrg: String,
            targetEmail: String?,
            previousAccountUuid: String?,
            backupPath: String?,
            notice: String?
        )
        case done(summary: String, detail: String, backup: String?)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    /// 预演得到的待补齐文件数；nil = 还没算出来或脚本不可用。
    @Published private(set) var pending: Int?
    /// 每个账号文件夹里的会话数。
    @Published private(set) var rows: [SessionRow] = []
    /// 已录入的登录态切片（键 = 小写 accountUuid）。
    @Published private(set) var savedSlices: [String: ClaudeDesktopSliceMeta] = [:]
    /// orgId(小写) -> accountUuid(小写)。
    @Published private(set) var orgToAccount: [String: String] = [:]
    /// 当前桌面端 config.json 里的账号 UUID（小写）。
    @Published private(set) var activeAccountUuid: String?

    struct SessionRow: Equatable {
        var number: Int
        var count: Int
    }

    init() {
        self.rows = Self.sessionRows()
        self.savedSlices = ClaudeDesktopSwitcher.listSlices()
        self.orgToAccount = ClaudeDesktopSwitcher.orgToAccountMap()
        self.activeAccountUuid = ClaudeDesktopSwitcher.currentAccountUuid()
    }

    /// 优先用 App 包里自带的脚本（仓库 `scripts/sync-claude-sessions`）；裸跑的开发版退回 `~/.tokei/scripts/`。
    static let scriptPath: String = {
        if let res = Bundle.main.resourcePath {
            let bundled = res + "/sync-claude-sessions"
            if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        }
        let userScript = TokeiPaths.tokeiDir().appendingPathComponent("scripts/sync-claude-sessions").path
        if FileManager.default.isExecutableFile(atPath: userScript) { return userScript }
        return userScript
    }()
    nonisolated static let sessionsRoot = TokeiPaths.claudeDesktopAppSupportDir()
        .appendingPathComponent("claude-code-sessions", isDirectory: true).path
    nonisolated static let backupRoot = TokeiPaths.claudeSessionsBackupDir.path

    var scriptAvailable: Bool { FileManager.default.isExecutableFile(atPath: Self.scriptPath) }
    var isRunning: Bool { if case .running = phase { return true }; return false }
    var isBusy: Bool {
        switch phase {
        case .running, .awaitingLogin: return true
        default: return false
        }
    }

    /// 按组织 ID 查找目标账号对应的已保存切片。
    func sliceMeta(forOrg rawOrg: String) -> ClaudeDesktopSliceMeta? {
        let org = rawOrg.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let acct = orgToAccount[org], let meta = savedSlices[acct] {
            return meta
        }
        if let direct = savedSlices.values.first(where: { $0.orgId?.lowercased() == org }) {
            return direct
        }
        // 双账号兜底：切片库里正好有两个账号且其中一个等于当前登录，则另一个就是目标账号。
        if savedSlices.count == 2, let active = activeAccountUuid,
           savedSlices[active] != nil,
           let other = savedSlices.first(where: { $0.key != active })?.value {
            return other
        }
        return nil
    }

    func hasSlice(forOrg org: String) -> Bool {
        sliceMeta(forOrg: org) != nil
    }

    /// 预演：不改任何东西，只数还差几个会话并读当前切片状态。
    func refresh() {
        guard !isRunning else { return }
        Task {
            let snapshot = await Self.inspectLocalState(scriptAvailable: scriptAvailable, scriptPath: Self.scriptPath)
            pending = snapshot.pending
            rows = snapshot.rows
            savedSlices = snapshot.slices
            orgToAccount = snapshot.orgToAccount
            activeAccountUuid = snapshot.activeAccountUuid
        }
    }

    // MARK: - 1. 一键热切（同步会话 + 保存当前号 + 切换登录态）

    func startSwitch(to target: ClaudeSwitchTarget, onCompleted: @escaping () -> Void = {}) {
        guard !isRunning else { return }
        guard let targetMeta = sliceMeta(forOrg: target.org) else {
            phase = .failed(L("尚未保存账号 %@ 的登录状态，请先首次登录。", "\(target.number)"))
            return
        }
        let targetUuid = targetMeta.accountUuid
        let mode = RunMode.switchAccount(targetNumber: target.number)
        Task {
            phase = .running(mode: mode, step: 0, waitingQuitConfirm: false)
            guard await quitClaudeGracefully(mode: mode) else { return }

            phase = .running(mode: mode, step: 1, waitingQuitConfirm: false)
            let backupResult = await Self.createBackup()
            guard case .success(let backupURL) = backupResult else {
                if case .failure(let msg) = backupResult { phase = .failed(msg) }
                _ = await Self.run("/usr/bin/open", ["-a", "Claude"])
                return
            }

            var copied = 0
            var sessionBackup: String?
            if scriptAvailable {
                let syncOut = await Self.run(Self.scriptPath, ["--apply"])
                if syncOut.ok {
                    copied = Self.parseCopied(syncOut.text)
                    sessionBackup = Self.parseBackupPath(syncOut.text)
                } else {
                    let msg = syncOut.text.split(separator: "\n").last.map(String.init) ?? L("会话同步失败")
                    _ = await Self.run("/usr/bin/open", ["-a", "Claude"])
                    phase = .failed(msg)
                    return
                }
            }

            phase = .running(mode: mode, step: 2, waitingQuitConfirm: false)
            let swapResult = await Self.performHotSwap(targetAccountUuid: targetUuid, backupURL: backupURL)
            switch swapResult {
            case .alreadyTarget:
                phase = .running(mode: mode, step: 3, waitingQuitConfirm: false)
                _ = await Self.run("/usr/bin/open", ["-a", "Claude"])
                await finishAndRefresh(
                    summary: L("当前已经是账号 %@", "\(target.number)"),
                    detail: copied > 0 ? L("已顺手补齐 %@ 个会话并重新打开 Claude。", "\(copied)") : L("已更新登录状态并重新打开 Claude。"),
                    backup: sessionBackup ?? backupURL.path,
                    onCompleted: onCompleted
                )
            case .switched:
                phase = .running(mode: mode, step: 3, waitingQuitConfirm: false)
                _ = await Self.run("/usr/bin/open", ["-a", "Claude"])
                let syncSummary = copied == 0
                    ? L("已一键切换到账号 %@（两边会话已一致）", "\(target.number)")
                    : L("已一键切换到账号 %@（补齐 %@ 个会话）", "\(target.number)", "\(copied)")
                await finishAndRefresh(
                    summary: syncSummary,
                    detail: L("Claude 已重新打开，Tokei 会在几秒内自动更新额度状态。若凭证到期出现登录页，点下方「重新登录」即可。"),
                    backup: sessionBackup ?? backupURL.path,
                    onCompleted: onCompleted
                )
            case .failed(let msg):
                _ = await Self.run("/usr/bin/open", ["-a", "Claude"])
                phase = .failed(msg)
            }
        }
    }

    // MARK: - 2. 首次登录 / 过期重新登录（全程不发 /logout）

    func startPrepareCapture(for target: ClaudeSwitchTarget) {
        guard !isRunning else { return }
        let mode = RunMode.prepareCapture(targetNumber: target.number)
        Task {
            phase = .running(mode: mode, step: 0, waitingQuitConfirm: false)
            guard await quitClaudeGracefully(mode: mode) else { return }

            phase = .running(mode: mode, step: 1, waitingQuitConfirm: false)
            let prep = await Self.prepareLocalCapture()
            guard case .success(let info) = prep else {
                if case .failure(let msg) = prep { phase = .failed(msg) }
                _ = await Self.run("/usr/bin/open", ["-a", "Claude"])
                return
            }

            phase = .running(mode: mode, step: 2, waitingQuitConfirm: false)
            _ = await Self.run("/usr/bin/open", ["-a", "Claude"])
            await reloadLocalState()
            phase = .awaitingLogin(
                targetNumber: target.number,
                targetOrg: target.org,
                targetEmail: target.email,
                previousAccountUuid: info.savedAccountUuid,
                backupPath: info.backupURL.path,
                notice: nil
            )
        }
    }

    func finishCapture(onCompleted: @escaping () -> Void = {}) {
        guard case .awaitingLogin(let targetNumber, let targetOrg, let targetEmail, let previousUuid, let backupPath, _) = phase else {
            return
        }
        let mode = RunMode.finishCapture(targetNumber: targetNumber)
        Task {
            phase = .running(mode: mode, step: 0, waitingQuitConfirm: false)
            guard await quitClaudeGracefully(mode: mode) else { return }

            phase = .running(mode: mode, step: 1, waitingQuitConfirm: false)
            let captureResult = await Self.captureSignedInAccount(
                targetNumber: targetNumber,
                targetOrg: targetOrg,
                targetEmail: targetEmail,
                previousAccountUuid: previousUuid
            )
            switch captureResult {
            case .notReady(let hint):
                _ = await Self.run("/usr/bin/open", ["-a", "Claude"])
                phase = .awaitingLogin(
                    targetNumber: targetNumber,
                    targetOrg: targetOrg,
                    targetEmail: targetEmail,
                    previousAccountUuid: previousUuid,
                    backupPath: backupPath,
                    notice: hint
                )
                return
            case .failed(let msg):
                _ = await Self.run("/usr/bin/open", ["-a", "Claude"])
                phase = .failed(msg)
                return
            case .saved:
                break
            }

            var copied = 0
            if scriptAvailable {
                let syncOut = await Self.run(Self.scriptPath, ["--apply"])
                if syncOut.ok { copied = Self.parseCopied(syncOut.text) }
            }

            phase = .running(mode: mode, step: 2, waitingQuitConfirm: false)
            _ = await Self.run("/usr/bin/open", ["-a", "Claude"])
            let summary = copied > 0
                ? L("已保存账号 %@ 并补齐 %@ 个会话", "\(targetNumber)", "\(copied)")
                : L("已保存账号 %@ 的登录状态", "\(targetNumber)")
            await finishAndRefresh(
                summary: summary,
                detail: L("两个账号的登录状态均已保存，以后可直接一键换号，无需再退出或收邮件。"),
                backup: backupPath,
                onCompleted: onCompleted
            )
        }
    }

    func cancelCapture(onCompleted: @escaping () -> Void = {}) {
        guard case .awaitingLogin(_, _, _, let previousUuid, let backupPath, _) = phase else { return }
        let mode = RunMode.restoreAfterCancel
        Task {
            phase = .running(mode: mode, step: 0, waitingQuitConfirm: false)
            guard await quitClaudeGracefully(mode: mode) else { return }

            phase = .running(mode: mode, step: 1, waitingQuitConfirm: false)
            let err = await Self.restorePreviousAccount(previousUuid: previousUuid, backupPath: backupPath)
            phase = .running(mode: mode, step: 2, waitingQuitConfirm: false)
            _ = await Self.run("/usr/bin/open", ["-a", "Claude"])
            await reloadLocalState()
            if let err {
                phase = .failed(err)
            } else {
                phase = .idle
                onCompleted()
            }
        }
    }

    // MARK: - 3. 只同步会话（保留原有功能）

    func start() {
        guard scriptAvailable, !isRunning else { return }
        let mode = RunMode.syncOnly
        Task {
            phase = .running(mode: mode, step: 0, waitingQuitConfirm: false)
            guard await quitClaudeGracefully(mode: mode) else { return }

            phase = .running(mode: mode, step: 1, waitingQuitConfirm: false)
            let out = await Self.run(Self.scriptPath, ["--apply"])
            guard out.ok else {
                phase = .failed(out.text.split(separator: "\n").last.map(String.init) ?? L("同步失败"))
                return
            }
            let copied = Self.parseCopied(out.text)
            let backup = Self.parseBackupPath(out.text)
            phase = .running(mode: mode, step: 2, waitingQuitConfirm: false)
            _ = await Self.run("/usr/bin/open", ["-a", "Claude"])
            await finishAndRefresh(
                summary: copied == 0 ? L("两个账号的会话已一致") : L("已补齐 %@ 个会话", "\(copied)"),
                detail: L("Claude 已重新打开，未改动登录状态。"),
                backup: backup,
                onCompleted: {}
            )
        }
    }

    func reset() { phase = .idle; refresh() }

    func openBackupFolder(_ path: String?) {
        let url = URL(fileURLWithPath: path ?? Self.backupRoot)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - 内部流程辅助

    private func reloadLocalState() async {
        let snapshot = await Self.inspectLocalState(scriptAvailable: scriptAvailable, scriptPath: Self.scriptPath)
        pending = snapshot.pending
        rows = snapshot.rows
        savedSlices = snapshot.slices
        orgToAccount = snapshot.orgToAccount
        activeAccountUuid = snapshot.activeAccountUuid
    }

    private func finishAndRefresh(summary: String, detail: String, backup: String?, onCompleted: @escaping () -> Void) async {
        await reloadLocalState()
        phase = .done(summary: summary, detail: detail, backup: backup)
        WakeOrchestrator.shared.notifyDesktopAccountChanged()
        onCompleted()
        // Claude 启动后 2–3 秒会写入新账号请求缓存，补一次刷新让界面立刻切到新账号。
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            WakeOrchestrator.shared.notifyDesktopAccountChanged()
            onCompleted()
            await reloadLocalState()
        }
    }

    private func quitClaudeGracefully(mode: RunMode) async -> Bool {
        if !Self.claudeRunning() { return true }
        _ = await Self.run("/usr/bin/osascript", ["-e", "tell application \"Claude\" to quit"])
        var waitedHalfSeconds = 0
        var sheetAttempted = false
        while Self.claudeRunning() && waitedHalfSeconds < 60 {
            if !sheetAttempted && waitedHalfSeconds >= 3 {
                sheetAttempted = true
                let clicked = await Self.tryConfirmQuitSheet()
                if !clicked && Self.claudeRunning() {
                    phase = .running(mode: mode, step: 0, waitingQuitConfirm: true)
                }
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled { return false }
            waitedHalfSeconds += 1
        }
        if Self.claudeRunning() {
            phase = .failed(L("Claude 30 秒内没有退出，已停止；没有改动任何文件。请手动退出 Claude 后重试。"))
            return false
        }
        // 给 Chromium SQLite / LevelDB 留 1.5 秒落盘缓冲，避免拷贝半写状态。
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        return true
    }

    // MARK: - 后台工作函数（nonisolated）

    private struct LocalSnapshot: Sendable {
        var pending: Int?
        var rows: [SessionRow]
        var slices: [String: ClaudeDesktopSliceMeta]
        var orgToAccount: [String: String]
        var activeAccountUuid: String?
    }

    private enum BackupResult: Sendable {
        case success(URL)
        case failure(String)
    }

    private enum HotSwapResult: Sendable {
        case switched
        case alreadyTarget
        case failed(String)
    }

    private struct PrepareCaptureInfo: Sendable {
        var savedAccountUuid: String?
        var backupURL: URL
    }

    private enum PrepareCaptureResult: Sendable {
        case success(PrepareCaptureInfo)
        case failure(String)
    }

    private enum CaptureSaveResult: Sendable {
        case saved(ClaudeDesktopSliceMeta)
        case notReady(String)
        case failed(String)
    }

    nonisolated private static func inspectLocalState(scriptAvailable: Bool, scriptPath: String) async -> LocalSnapshot {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                var pending: Int?
                if scriptAvailable {
                    let result = SubprocessRunner.run(
                        executableURL: URL(fileURLWithPath: scriptPath),
                        arguments: [],
                        timeout: 20,
                        mergeStderr: true
                    )
                    if result.succeeded {
                        pending = parsePending(result.stdoutText)
                    }
                }
                let rows = sessionRows()
                let slices = ClaudeDesktopSwitcher.listSlices()
                let map = ClaudeDesktopSwitcher.orgToAccountMap()
                let active = ClaudeDesktopSwitcher.currentAccountUuid()
                cont.resume(returning: LocalSnapshot(
                    pending: pending,
                    rows: rows,
                    slices: slices,
                    orgToAccount: map,
                    activeAccountUuid: active
                ))
            }
        }
    }

    nonisolated private static func createBackup() async -> BackupResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let url = try ClaudeDesktopSwitcher.backup()
                    cont.resume(returning: .success(url))
                } catch let e as ClaudeDesktopSwitchError {
                    cont.resume(returning: .failure(e.localizedDescriptionZh))
                } catch {
                    cont.resume(returning: .failure(error.localizedDescription))
                }
            }
        }
    }

    nonisolated private static func performHotSwap(targetAccountUuid: String, backupURL: URL) async -> HotSwapResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let current = ClaudeDesktopSwitcher.currentAccountUuid()
                    if let current {
                        _ = try? ClaudeDesktopSwitcher.saveCurrent()
                        if current == targetAccountUuid.lowercased() {
                            cont.resume(returning: .alreadyTarget)
                            return
                        }
                    }
                    try ClaudeDesktopSwitcher.restore(accountUuid: targetAccountUuid)
                    cont.resume(returning: .switched)
                } catch let e as ClaudeDesktopSwitchError {
                    try? ClaudeDesktopSwitcher.rollback(from: backupURL)
                    cont.resume(returning: .failed(e.localizedDescriptionZh + "（已自动恢复原登录态）"))
                } catch {
                    try? ClaudeDesktopSwitcher.rollback(from: backupURL)
                    cont.resume(returning: .failed(error.localizedDescription + "（已自动恢复原登录态）"))
                }
            }
        }
    }

    nonisolated private static func prepareLocalCapture() async -> PrepareCaptureResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try ClaudeDesktopSwitcher.prepareCapture()
                    cont.resume(returning: .success(PrepareCaptureInfo(
                        savedAccountUuid: result.savedAccountUuid,
                        backupURL: result.backupURL
                    )))
                } catch let e as ClaudeDesktopSwitchError {
                    cont.resume(returning: .failure(e.localizedDescriptionZh))
                } catch {
                    cont.resume(returning: .failure(error.localizedDescription))
                }
            }
        }
    }

    nonisolated private static func captureSignedInAccount(
        targetNumber: Int,
        targetOrg: String,
        targetEmail: String?,
        previousAccountUuid: String?
    ) async -> CaptureSaveResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let active = ClaudeDesktopSwitcher.currentAccountUuid() else {
                    cont.resume(returning: .notReady("还没检测到新账号登录，请在 Claude 完成登录后再点保存。"))
                    return
                }
                if let prev = previousAccountUuid?.lowercased(), active == prev {
                    let label = (targetEmail?.isEmpty == false)
                        ? "账号 \(targetNumber)（\(targetEmail!)）"
                        : "账号 \(targetNumber)"
                    cont.resume(returning: .notReady("当前登录的还是原账号，请确认已登录 \(label) 后再点保存。"))
                    return
                }
                do {
                    let meta = try ClaudeDesktopSwitcher.saveCurrent(orgHint: targetOrg)
                    cont.resume(returning: .saved(meta))
                } catch let e as ClaudeDesktopSwitchError {
                    cont.resume(returning: .failed(e.localizedDescriptionZh))
                } catch {
                    cont.resume(returning: .failed(error.localizedDescription))
                }
            }
        }
    }

    nonisolated private static func restorePreviousAccount(previousUuid: String?, backupPath: String?) async -> String? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                if let previousUuid {
                    do {
                        try ClaudeDesktopSwitcher.restore(accountUuid: previousUuid)
                        cont.resume(returning: nil)
                        return
                    } catch {}
                }
                if let backupPath {
                    do {
                        try ClaudeDesktopSwitcher.rollback(from: URL(fileURLWithPath: backupPath))
                        cont.resume(returning: nil)
                        return
                    } catch {}
                }
                cont.resume(returning: previousUuid == nil ? nil : "恢复原账号失败，请从备份文件夹还原。")
            }
        }
    }

    // MARK: - 远程会话退出确认弹窗自动点击（先原生 AX，再回退 cua-driver）

    nonisolated private static func tryConfirmQuitSheet() async -> Bool {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let pid = claudeMainPID() else {
                    cont.resume(returning: false)
                    return
                }
                if clickQuitSheetViaAX(pid: pid) {
                    cont.resume(returning: true)
                    return
                }
                if clickQuitSheetViaCuaDriver(pid: pid) {
                    cont.resume(returning: true)
                    return
                }
                cont.resume(returning: false)
            }
        }
    }

    nonisolated private static func claudeMainPID() -> pid_t? {
        let r = SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axo", "pid,command"],
            timeout: 5,
            mergeStderr: false
        )
        guard r.succeeded else { return nil }
        for line in r.stdoutText.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let space = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }) else { continue }
            let pidStr = String(trimmed[..<space])
            let cmd = trimmed[space...].trimmingCharacters(in: .whitespaces)
            if cmd == "/Applications/Claude.app/Contents/MacOS/Claude", let pid = pid_t(pidStr) {
                return pid
            }
        }
        return nil
    }

    nonisolated private static func clickQuitSheetViaAX(pid: pid_t) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let app = AXUIElementCreateApplication(pid)
        var windowsValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsValue) == .success,
              let windows = windowsValue as? [AXUIElement]
        else { return false }
        for window in windows {
            if let button = findQuitButtonInSheet(of: window) {
                return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
            }
        }
        return false
    }

    nonisolated private static func findQuitButtonInSheet(of element: AXUIElement) -> AXUIElement? {
        var childrenValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenValue) == .success,
              let children = childrenValue as? [AXUIElement]
        else { return nil }
        for child in children {
            var roleValue: CFTypeRef?
            let role = (AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleValue) == .success)
                ? (roleValue as? String) : nil
            if role == (kAXSheetRole as String) {
                var sheetChildrenVal: CFTypeRef?
                if AXUIElementCopyAttributeValue(child, kAXChildrenAttribute as CFString, &sheetChildrenVal) == .success,
                   let sheetChildren = sheetChildrenVal as? [AXUIElement] {
                    for sc in sheetChildren {
                        var scRoleVal: CFTypeRef?
                        var scTitleVal: CFTypeRef?
                        let scRole = (AXUIElementCopyAttributeValue(sc, kAXRoleAttribute as CFString, &scRoleVal) == .success)
                            ? (scRoleVal as? String) : nil
                        let scTitle = (AXUIElementCopyAttributeValue(sc, kAXTitleAttribute as CFString, &scTitleVal) == .success)
                            ? (scTitleVal as? String) : nil
                        if scRole == (kAXButtonRole as String), let scTitle, scTitle == "退出" || scTitle == "Quit" {
                            return sc
                        }
                    }
                }
            }
        }
        return nil
    }

    nonisolated private static func findCuaDriverPath() -> String? {
        let candidates = [
            TokeiPaths.homeDirectory().appendingPathComponent(".local/bin/cua-driver").path,
            "/opt/homebrew/bin/cua-driver",
            "/usr/local/bin/cua-driver",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    nonisolated private static func clickQuitSheetViaCuaDriver(pid: pid_t) -> Bool {
        guard let cuaPath = findCuaDriverPath() else { return false }
        let cuaURL = URL(fileURLWithPath: cuaPath)
        let session = "tokei-claude-quit-\(getpid())"
        defer {
            _ = SubprocessRunner.run(
                executableURL: cuaURL,
                arguments: ["end_session", "{\"session\":\"\(session)\"}"],
                timeout: 4,
                mergeStderr: true
            )
        }
        let lw = SubprocessRunner.run(
            executableURL: cuaURL,
            arguments: ["list_windows", "{\"pid\":\(pid)}"],
            timeout: 5,
            mergeStderr: false
        )
        guard lw.succeeded,
              let lwData = lw.stdoutText.data(using: .utf8),
              let lwObj = (try? JSONSerialization.jsonObject(with: lwData)) as? [String: Any],
              let windows = lwObj["windows"] as? [[String: Any]]
        else { return false }

        let titled = windows.filter { ($0["title"] as? String) == "Claude" }
        let targets = titled.isEmpty ? windows : titled
        for w in targets {
            guard let wid = w["window_id"] as? Int else { continue }
            let queryArgs: [String: Any] = [
                "pid": Int(pid),
                "window_id": wid,
                "query": "退出|Quit",
                "tree_format": "elements",
                "include_screenshot": false,
                "session": session,
            ]
            guard let queryJSON = try? JSONSerialization.data(withJSONObject: queryArgs),
                  let queryStr = String(data: queryJSON, encoding: .utf8)
            else { continue }
            let gs = SubprocessRunner.run(
                executableURL: cuaURL,
                arguments: ["get_window_state", queryStr],
                timeout: 5,
                mergeStderr: false
            )
            guard gs.succeeded,
                  let gsData = gs.stdoutText.data(using: .utf8),
                  let gsObj = (try? JSONSerialization.jsonObject(with: gsData)) as? [String: Any],
                  let elems = gsObj["elements"] as? [[String: Any]]
            else { continue }

            let sheetIndices = Set(elems.compactMap { e -> Int? in
                guard (e["role"] as? String) == "AXSheet" else { return nil }
                return e["element_index"] as? Int
            })
            guard !sheetIndices.isEmpty else { continue }

            for e in elems {
                guard (e["role"] as? String) == "AXButton",
                      let parentIdx = e["parent_index"] as? Int,
                      sheetIndices.contains(parentIdx),
                      let token = e["element_token"] as? String
                else { continue }
                let label = ((e["label"] as? String) ?? (e["title"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard label == "退出" || label == "Quit" else { continue }

                let clickArgs: [String: Any] = [
                    "target": ["kind": "window", "pid": Int(pid), "window_id": wid],
                    "element_token": token,
                    "session": session,
                ]
                guard let clickJSON = try? JSONSerialization.data(withJSONObject: clickArgs),
                      let clickStr = String(data: clickJSON, encoding: .utf8)
                else { continue }
                let clickRes = SubprocessRunner.run(
                    executableURL: cuaURL,
                    arguments: ["click", clickStr],
                    timeout: 5,
                    mergeStderr: true
                )
                if clickRes.succeeded { return true }
            }
        }
        return false
    }

    // MARK: - 解析与辅助（纯函数，便于测试）

    /// 预演输出末行形如「预演结束，共 5 个文件…」；「无需补齐」= 0。
    nonisolated static func parsePending(_ text: String) -> Int? {
        if text.contains("无需补齐") { return 0 }  // l10n-ignore
        guard let r = text.range(of: "共 ") else { return nil }  // l10n-ignore
        return Int(text[r.upperBound...].prefix { $0.isNumber })
    }

    /// 真正复制后末行形如「完成：复制了 69 个文件…」。
    nonisolated static func parseCopied(_ text: String) -> Int {
        if text.contains("无需补齐") { return 0 }  // l10n-ignore
        guard let r = text.range(of: "复制了 ") else { return 0 }  // l10n-ignore
        return Int(text[r.upperBound...].prefix { $0.isNumber }) ?? 0
    }

    nonisolated static func parseBackupPath(_ text: String) -> String? {
        text.split(separator: "\n")
            .first { $0.contains("已整夹备份到") }  // l10n-ignore
            .map { String($0.components(separatedBy: "已整夹备份到 ").last ?? "") }  // l10n-ignore
    }

    /// 目录结构是 <账号文件夹>/<组织 ID>/local_*.json，组织 ID 正好是账号记录的键。
    nonisolated static func sessionRows() -> [SessionRow] {
        let fm = FileManager.default
        guard let accts = try? fm.contentsOfDirectory(atPath: sessionsRoot).sorted() else { return [] }
        let registry = ClaudeAccounts.load().accounts
        var counts: [Int] = [], numbers: [Int?] = []
        for a in accts where !a.hasPrefix(".") {
            let acct = sessionsRoot + "/" + a
            let orgs = ((try? fm.contentsOfDirectory(atPath: acct)) ?? []).filter { !$0.hasPrefix(".") }
            counts.append(orgs.reduce(0) { sum, o in
                let files = (try? fm.contentsOfDirectory(atPath: acct + "/" + o)) ?? []
                return sum + files.filter { $0.hasPrefix("local_") && $0.hasSuffix(".json") }.count
            })
            let nums = Set(orgs.compactMap { registry[$0.lowercased()]?.number })
            numbers.append(nums.count == 1 && orgs.allSatisfy { registry[$0.lowercased()] != nil } ? nums.first : nil)
        }
        let mapped = numbers.compactMap { $0 }
        if mapped.count == numbers.count, Set(mapped).count == mapped.count {
            return zip(mapped, counts).map { SessionRow(number: $0, count: $1) }.sorted { $0.number < $1.number }
        }
        return counts.enumerated().map { SessionRow(number: $0.offset + 1, count: $0.element) }
    }

    nonisolated static func claudeRunning() -> Bool {
        let r = SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axo", "command"],
            timeout: 5,
            mergeStderr: false
        )
        if r.succeeded {
            for line in r.stdoutText.split(separator: "\n") {
                let cmd = line.trimmingCharacters(in: .whitespaces)
                if cmd == "/Applications/Claude.app/Contents/MacOS/Claude"
                    || cmd.hasPrefix("/Applications/Claude.app/Contents/Frameworks/Claude Helper") {
                    return true
                }
            }
            return false
        }
        return true
    }

    nonisolated private static func run(_ exe: String, _ args: [String]) async -> (ok: Bool, text: String) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = SubprocessRunner.run(
                    executableURL: URL(fileURLWithPath: exe),
                    arguments: args,
                    timeout: 60,
                    mergeStderr: true
                )
                if let err = result.launchError {
                    cont.resume(returning: (false, err))
                    return
                }
                cont.resume(returning: (result.succeeded, result.stdoutText))
            }
        }
    }
}

/// Claude 卡里的换号与会话同步：一键热切、首次/过期录入、只同步会话、进行中步骤、完成 / 失败。
struct ClaudeSessionSyncSection: View {
    @ObservedObject var sync: AccountSync
    var target: ClaudeSwitchTarget?
    /// 放在可展开行下面时不再画自己的标题（标题和状态胶囊在那一行上），说明直接写出来。
    var showsHeader = true
    var onCompleted: () -> Void = {}

    private enum ConfirmAction: Equatable {
        case switchAccount
        case capture
        case syncOnly
    }

    @State private var confirmAction: ConfirmAction?
    @State private var showWhy = false
    @State private var copiedEmail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsHeader {
                HStack {
                    Label(L("换号与同步"), systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: Theme.fontSize(12.5), weight: .semibold))
                    Spacer(minLength: 4)
                    ClaudeSessionSyncChip(sync: sync, targetOrg: target?.org)
                }
            }
            switch sync.phase {
            case .idle:
                idleBody
            case .running(let mode, let step, let waitingQuitConfirm):
                runningBody(mode: mode, step: step, waitingQuitConfirm: waitingQuitConfirm)
            case .awaitingLogin(let targetNumber, _, let targetEmail, let previousUuid, _, let notice):
                awaitingLoginBody(
                    targetNumber: targetNumber,
                    targetEmail: targetEmail,
                    hasPreviousAccount: previousUuid != nil,
                    notice: notice
                )
            case .done(let summary, let detail, let backup):
                doneBody(summary: summary, detail: detail, backup: backup)
            case .failed(let msg):
                failedBody(msg)
            }
        }
    }

    @ViewBuilder
    private var idleBody: some View {
        let sliceMeta = target.flatMap { sync.sliceMeta(forOrg: $0.org) }
        let hasTargetSlice = sliceMeta != nil
        let pending = sync.pending ?? 0

        if !sync.rows.isEmpty {
            HStack(spacing: 8) {
                ForEach(Array(sync.rows.enumerated()), id: \.offset) { i, row in
                    if i > 0 { Text("·").foregroundStyle(Theme.tTertiary) }
                    AccountBadge(number: row.number, tint: Theme.claude, size: 15)
                    Text(L("%@ 个会话", "\(row.count)")).font(.num(Theme.fontSize(11.5), .semibold))
                }
            }
            .font(.system(size: Theme.fontSize(11.5)))
            .padding(.horizontal, showsHeader ? 0 : 2)
        }

        if let meta = sliceMeta, let target {
            let age = ClaudeDesktopSwitcher.sliceAgeDays(meta)
            if age >= ClaudeDesktopSwitcher.cookieWarnDays {
                Text(L("账号 %@ 的登录状态已保存 %@ 天，临近 28 天有效期；若切换后出现登录页，点下方「重新登录」即可。", "\(target.number)", "\(age)"))
                    .font(.system(size: Theme.fontSize(10.5)))
                    .foregroundStyle(Theme.warnOrange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        if let action = confirmAction {
            confirmBox(for: action, hasTargetSlice: hasTargetSlice)
        } else {
            if let target {
                if hasTargetSlice {
                    let title = pending > 0
                        ? L("同步 %@ 个会话，一键换到账号 %@", "\(pending)", "\(target.number)")
                        : L("一键换到账号 %@", "\(target.number)")
                    syncButton(title, solid: true) {
                        withAnimation(Motion.expand) { confirmAction = .switchAccount }
                    }
                } else {
                    let title = L("首次登录账号 %@", "\(target.number)")
                    syncButton(title, solid: true) {
                        withAnimation(Motion.expand) { confirmAction = .capture }
                    }
                }

                HStack(spacing: 8) {
                    if sync.scriptAvailable {
                        smallButton(pending > 0 ? L("只同步 %@ 个会话", "\(pending)") : L("只同步会话"), solid: false) {
                            withAnimation(Motion.expand) { confirmAction = .syncOnly }
                        }
                    }
                    if hasTargetSlice {
                        smallButton(L("重新登录"), solid: false) {
                            withAnimation(Motion.expand) { confirmAction = .capture }
                        }
                    }
                }
            } else if sync.scriptAvailable {
                let title = pending > 0
                    ? L("同步 %@ 个会话", "\(pending)")
                    : L("同步会话")
                syncButton(title, solid: false) {
                    withAnimation(Motion.expand) { confirmAction = .syncOnly }
                }
            } else {
                Text(L("没找到内置会话同步脚本"))
                    .font(.system(size: Theme.fontSize(11.5))).foregroundStyle(Theme.warnOrange)
            }

            let whyText: String = {
                if let target, !hasTargetSlice {
                    return L("首次登录不会退出当前账号（保留服务端登录），只清本地文件打开登录页；登录后保存一次，以后换到账号 %@ 只需约 6 秒，不用再收邮件。", "\(target.number)")
                }
                return L("一键换号会优雅退出 Claude（正在跑的会话会中断），先保存当前号登录状态并补齐缺失会话，再直接切换到另一个号，无需退出或收验证邮件。")
            }()
            let why = Text(whyText)
                .font(.system(size: Theme.fontSize(10.5))).foregroundStyle(Theme.tTertiary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 0) {
                Button { Disclosure.toggle($showWhy) } label: {
                    HStack(spacing: 4) {
                        Label(showWhy ? L("收起说明") : L("换号时会发生什么"), systemImage: "info.circle")
                        DisclosureChevron(open: showWhy, size: 8)
                    }
                    .font(.system(size: Theme.fontSize(10.5))).foregroundStyle(Theme.tTertiary)
                }
                .buttonStyle(.plain)
                DisclosureReveal(open: showWhy) { why.padding(.top, 8) }
            }
        }
    }

    private func confirmBox(for action: ConfirmAction, hasTargetSlice: Bool) -> some View {
        let (heading, desc, confirmTitle): (String, String, String) = {
            let num = target?.number ?? 2
            switch action {
            case .switchAccount:
                return (
                    L("现在退出 Claude 并一键切换到账号 %@？", "\(num)"),
                    L("正在运行的 Claude 会话会中断。会先保存当前账号登录状态、备份并补齐会话，再直接切换并重新打开 Claude。"),
                    L("立即切换")
                )
            case .capture:
                return (
                    hasTargetSlice ? L("重新登录账号 %@？", "\(num)") : L("首次登录账号 %@？", "\(num)"),
                    L("会先保存当前账号的登录状态（不会退出服务端），再打开登录页让你登录账号 %@；登完回到这里点保存即可。", "\(num)"),
                    L("去登录")
                )
            case .syncOnly:
                return (
                    L("现在退出 Claude 并同步会话？"),
                    L("正在运行的 Claude 会话会中断。只补齐缺失的会话，不切换账号。"),
                    L("同步")
                )
            }
        }()

        return VStack(alignment: .leading, spacing: 8) {
            Text(heading).font(.system(size: Theme.fontSize(12), weight: .semibold))
            if action == .capture, let email = target?.email, !email.isEmpty {
                emailCopyRow(email)
            }
            Text(desc)
                .font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                smallButton(confirmTitle, solid: true) {
                    withAnimation(Motion.expand) { confirmAction = nil }
                    switch action {
                    case .switchAccount:
                        if let target { sync.startSwitch(to: target, onCompleted: onCompleted) }
                    case .capture:
                        if let target { sync.startPrepareCapture(for: target) }
                    case .syncOnly:
                        sync.start()
                    }
                }
                smallButton(L("取消"), solid: false) {
                    withAnimation(Motion.expand) { confirmAction = nil }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.controlFill))
    }

    private func runningBody(mode: AccountSync.RunMode, step: Int, waitingQuitConfirm: Bool) -> some View {
        let steps: [String] = {
            switch mode {
            case .switchAccount(let num):
                return [
                    L("退出 Claude 桌面 App"),
                    L("备份并补齐缺失的会话"),
                    L("保存当前账号并切换到账号 %@", "\(num)"),
                    L("重新打开 Claude"),
                ]
            case .syncOnly:
                return [
                    L("退出 Claude 桌面 App"),
                    L("整夹备份并复制缺失的会话"),
                    L("重新打开 Claude"),
                ]
            case .prepareCapture:
                return [
                    L("退出 Claude 桌面 App"),
                    L("备份并保护当前账号登录状态"),
                    L("打开登录页等待登录"),
                ]
            case .finishCapture(let num):
                return [
                    L("退出 Claude 桌面 App"),
                    L("保存账号 %@ 登录状态并补齐会话", "\(num)"),
                    L("重新打开 Claude"),
                ]
            case .restoreAfterCancel:
                return [
                    L("退出 Claude 桌面 App"),
                    L("恢复原账号登录状态"),
                    L("重新打开 Claude"),
                ]
            }
        }()

        return VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(steps.enumerated()), id: \.offset) { idx, title in
                let state = step > idx ? 2 : (step == idx ? 1 : 0)
                stepRow(title, state: state)
            }
            if waitingQuitConfirm && step == 0 {
                Text(L("请在 Claude 弹出的确认框中点「退出」以继续…"))
                    .font(.system(size: Theme.fontSize(10.5)))
                    .foregroundStyle(Theme.warnOrange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func awaitingLoginBody(
        targetNumber: Int,
        targetEmail: String?,
        hasPreviousAccount: Bool,
        notice: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("等待登录账号 %@", "\(targetNumber)"))
                .font(.system(size: Theme.fontSize(12), weight: .semibold))
            if let email = targetEmail, !email.isEmpty {
                emailCopyRow(email)
            }
            Text(hasPreviousAccount
                 ? L("原账号登录状态已安全保留。请在 Claude 登录上面这个账号，看到主界面后点下方保存：")
                 : L("请在 Claude 登录上面这个账号，看到主界面后点下方保存："))
                .font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let notice {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.warnOrange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            syncButton(L("已登录，保存并完成"), solid: true) {
                sync.finishCapture(onCompleted: onCompleted)
            }
            smallButton(hasPreviousAccount ? L("取消并恢复原账号") : L("取消"), solid: false) {
                sync.cancelCapture(onCompleted: onCompleted)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.controlFill))
    }

    private func emailCopyRow(_ email: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "envelope.fill")
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.accent)
            Text(email)
                .font(.num(Theme.fontSize(11), .semibold))
                .foregroundStyle(Theme.tPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(email, forType: .string)
                copiedEmail = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedEmail = false }
            } label: {
                Text(copiedEmail ? L("已复制") : L("复制邮箱"))
                    .font(.system(size: Theme.fontSize(10.5), weight: .medium))
                    .foregroundStyle(copiedEmail ? Theme.okGreen : Theme.accent)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill((copiedEmail ? Theme.okGreen : Theme.accent).opacity(0.14)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.cardFill))
    }

    private func doneBody(summary: String, detail: String, backup: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            stepRow(summary, state: 2)
            Text(detail)
                .font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if backup != nil {
                    smallButton(L("打开备份文件夹"), solid: false) { sync.openBackupFolder(backup) }
                }
                smallButton(L("完成"), solid: false) { sync.reset() }
            }
        }
    }

    private func failedBody(_ msg: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(msg, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: Theme.fontSize(11.5))).foregroundStyle(Theme.warnOrange)
                .fixedSize(horizontal: false, vertical: true)
            smallButton(L("返回"), solid: false) { sync.reset() }
        }
    }

    /// state: 0 等待 · 1 进行中 · 2 完成
    private func stepRow(_ title: String, state: Int) -> some View {
        HStack(spacing: 8) {
            switch state {
            case 2: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.okGreen)
            case 1: ProgressView().controlSize(.mini)
            default: Image(systemName: "circle").foregroundStyle(Theme.tTertiary)
            }
            Text(title).font(.system(size: Theme.fontSize(12.5)))
                .foregroundStyle(state == 0 ? Theme.tTertiary : Theme.tPrimary)
        }
    }

    private func syncButton(_ title: String, solid: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: Theme.fontSize(12.5), weight: .semibold))
                .foregroundStyle(solid ? Theme.onAccent : Theme.accent)
                .frame(maxWidth: .infinity).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(solid ? Theme.accent : Theme.accent.opacity(0.14)))
        }
        .buttonStyle(.plain)
    }

    private func smallButton(_ title: String, solid: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: Theme.fontSize(11), weight: .medium))
                .foregroundStyle(solid ? Theme.onAccent : Theme.tPrimary)
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(Capsule().fill(solid ? Theme.accent : Theme.controlFill))
        }
        .buttonStyle(.plain)
    }
}

/// 换号与会话同步的状态胶囊。
struct ClaudeSessionSyncChip: View {
    @ObservedObject var sync: AccountSync
    var targetOrg: String? = nil

    var body: some View { statusChip }

    @ViewBuilder
    private var statusChip: some View {
        switch sync.phase {
        case .running(let mode, _, _):
            switch mode {
            case .switchAccount: AccountChip(text: L("切号中"), color: Theme.warnOrange)
            case .prepareCapture: AccountChip(text: L("准备登录"), color: Theme.warnOrange)
            case .finishCapture: AccountChip(text: L("保存中"), color: Theme.warnOrange)
            case .restoreAfterCancel: AccountChip(text: L("恢复中"), color: Theme.warnOrange)
            case .syncOnly: AccountChip(text: L("同步中"), color: Theme.warnOrange)
            }
        case .awaitingLogin:
            AccountChip(text: L("等待登录"), color: Theme.warnOrange)
        case .done:
            AccountChip(text: L("已完成"), color: Theme.okGreen)
        case .failed:
            AccountChip(text: L("失败"), color: Theme.warnOrange)
        case .idle:
            if let targetOrg {
                if !sync.hasSlice(forOrg: targetOrg) {
                    AccountChip(text: L("待首次登录"), color: Theme.warnOrange)
                } else if let pending = sync.pending, pending > 0 {
                    AccountChip(text: L("待补齐 %@", "\(pending)"), color: Theme.warnOrange)
                } else {
                    AccountChip(text: L("可一键换号"), color: Theme.okGreen)
                }
            } else if !sync.scriptAvailable {
                AccountChip(text: L("不可用"), color: Theme.warnOrange)
            } else if let pending = sync.pending, pending > 0 {
                AccountChip(text: L("待补齐 %@", "\(pending)"), color: Theme.warnOrange)
            } else if sync.pending != nil {
                AccountChip(text: L("两边一致"), color: Theme.okGreen)
            }
        }
    }
}
