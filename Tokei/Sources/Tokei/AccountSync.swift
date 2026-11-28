import AppKit
import Foundation
import SwiftUI

// 「账号」页：Claude 桌面版按账号分开存会话列表，切号后另一个账号的会话在左侧列表里看不到。
// 同步 = 调用 App 包里自带的 sync-claude-sessions（只复制缺的会话、不覆盖、先整夹备份）。
// 复制必须在 Claude 桌面 App 退出时做，所以流程是：确认 → 退出 App → 同步 → 重新打开。

@MainActor
final class AccountSync: ObservableObject {
    enum Phase: Equatable {
        case idle
        case running(step: Int)   // 0 退出 App · 1 同步（含备份）· 2 重新打开
        case done(copied: Int, backup: String?)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    /// 预演得到的待补齐文件数；nil = 还没算出来或脚本不可用。
    @Published private(set) var pending: Int?
    /// 每个账号文件夹里的会话数。能靠组织 ID 对上账号记录时，编号就是记录里的编号并按它排序（与总览、额度页一致）；
    /// 对不上时退回按账号文件夹名排序、编号按排列顺序。
    @Published private(set) var rows: [SessionRow] = []

    struct SessionRow: Equatable {
        var number: Int
        var count: Int
    }

    /// 优先用 App 包里自带的脚本（仓库 `scripts/sync-claude-sessions`）；裸跑的开发版没有包，退回 ~/.agents/bin。
    static let scriptPath: String = {
        if let res = Bundle.main.resourcePath {
            let bundled = res + "/sync-claude-sessions"
            if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        }
        return NSHomeDirectory() + "/.agents/bin/sync-claude-sessions"
    }()
    static let sessionsRoot = NSHomeDirectory() + "/Library/Application Support/Claude/claude-code-sessions"
    static let backupRoot = NSHomeDirectory() + "/.agents/backups/claude-code-sessions"

    var scriptAvailable: Bool { FileManager.default.isExecutableFile(atPath: Self.scriptPath) }
    var isRunning: Bool { if case .running = phase { return true }; return false }

    /// 预演：不改任何东西，只数还差几个。
    func refresh() {
        guard scriptAvailable, !isRunning else { pending = nil; return }
        Task {
            let out = await Self.run(Self.scriptPath, [])
            let n = Self.parsePending(out.text)
            let c = Self.sessionRows()
            pending = out.ok ? n : nil
            rows = c
        }
    }

    func start() {
        guard scriptAvailable, !isRunning else { return }
        Task {
            phase = .running(step: 0)
            if Self.claudeRunning() {
                _ = await Self.run("/usr/bin/osascript", ["-e", "tell application \"Claude\" to quit"])
                var waited = 0
                while Self.claudeRunning() && waited < 30 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if Task.isCancelled { return }
                    waited += 1
                }
                if Self.claudeRunning() {
                    phase = .failed(L("Claude 30 秒内没有退出，已停止；没有改动任何文件。请手动退出 Claude 后重试。"))
                    return
                }
            }
            phase = .running(step: 1)
            let out = await Self.run(Self.scriptPath, ["--apply"])
            guard out.ok else {
                phase = .failed(out.text.split(separator: "\n").last.map(String.init) ?? L("同步失败"))
                return
            }
            let copied = Self.parseCopied(out.text)
            let backup = out.text.split(separator: "\n")
                .first { $0.contains("已整夹备份到") }  // l10n-ignore
                .map { String($0.components(separatedBy: "已整夹备份到 ").last ?? "") }  // l10n-ignore
            phase = .running(step: 2)
            _ = await Self.run("/usr/bin/open", ["-a", "Claude"])
            phase = .done(copied: copied, backup: backup)
            rows = Self.sessionRows()
            pending = 0
        }
    }

    func reset() { phase = .idle; refresh() }

    func openBackupFolder(_ path: String?) {
        let url = URL(fileURLWithPath: path ?? Self.backupRoot)
        NSWorkspace.shared.activateFileViewerSelecting([url])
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

    /// 目录结构是 <账号文件夹>/<组织 ID>/local_*.json，组织 ID 正好是账号记录的键。
    /// 每个账号文件夹下的组织都对得上、且只对到同一个编号，才算可靠对应；有一个对不上就整体退回按排列顺序编号。
    nonisolated static func sessionRows() -> [SessionRow] {
        let fm = FileManager.default
        guard let accts = try? fm.contentsOfDirectory(atPath: sessionsRoot).sorted() else { return [] }
        let registry = ClaudeAccounts.load().accounts
        var counts: [Int] = [], numbers: [Int?] = []
        for a in accts {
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

    static func claudeRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleURL?.path == "/Applications/Claude.app"
        }
    }

    nonisolated private static func run(_ exe: String, _ args: [String]) async -> (ok: Bool, text: String) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = args
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = pipe
                do { try p.run() } catch { cont.resume(returning: (false, "\(error)")); return }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                cont.resume(returning: (p.terminationStatus == 0, String(decoding: data, as: UTF8.self)))
            }
        }
    }
}

/// 「账号」页：按工具聚合，一个工具一张卡（Codex / Claude / Grok / Grok Bot）；会话同步放在 Claude 卡里所选账号下面。
struct AccountsPageView: View {
    let store: Store
    /// 观察面板闸门而不是 Store：面板收起时不随后台刷新重算（见 StoreGate）。
    @ObservedObject private var gate: StoreGate
    /// 跳到设置「AI 工具」里某一行（参数是那一行的 key，如 "ai-grok"）。
    var onOpenSettings: (String) -> Void

    init(store: Store, onOpenSettings: @escaping (String) -> Void = { _ in }) {
        self.store = store
        self._gate = ObservedObject(wrappedValue: store.gate)
        self.onOpenSettings = onOpenSettings
    }
    @StateObject private var sync = AccountSync()
    @AppStorage("grokLiveQuotaEnabled") private var grokLiveQuotaEnabled = false
    @AppStorage("grokBotQuotaEnabled") private var grokBotQuotaEnabled = false

    var body: some View {
        let usage = store.usage
        VStack(alignment: .leading, spacing: Theme.cardSpacing + 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(L("账号额度")).font(.system(size: Theme.fontSize(14), weight: .semibold))
                Spacer()
                Text(L("读自本机缓存 · 剩余额度"))
                    .font(.system(size: Theme.fontSize(10.5))).foregroundStyle(Theme.tTertiary)
            }
            .padding(.horizontal, 4)
            .staggerIn(0)

            if let claude = usage?.claude {
                ClaudeAccountsCard(claude: claude, sync: sync, onChange: { store.refresh() }).staggerIn(1)
            }
            if let codex = usage?.codex, CodexAccountCard.hasContent(codex) {
                CodexAccountCard(codex: codex).staggerIn(2)
            }
            if let agy = usage?.antigravity, AntigravityAccountCard.isVisible(agy) {
                AntigravityAccountCard(quota: agy).staggerIn(3)
            }
            if let bot = usage?.grokBot.quota,
               GrokBotAccountCard.isVisible(bot, queryEnabled: grokBotQuotaEnabled) {
                GrokBotAccountCard(quota: bot, queryEnabled: grokBotQuotaEnabled).staggerIn(4)
            }
            if let grok = usage?.grok, GrokAccountCard.isVisible(grok, liveEnabled: grokLiveQuotaEnabled) {
                GrokAccountCard(grok: grok, liveEnabled: grokLiveQuotaEnabled,
                                onOpenSettings: { onOpenSettings("ai-grok") }).staggerIn(5)
            }
        }
        .onAppear { sync.refresh() }
    }
}

/// Claude 卡里的会话同步：会话数、待补齐几个、按钮与确认、进行中的三步、完成 / 失败。
/// `target` = 分段控件选中的、没登录的那个账号编号：按钮写成「换到这个账号」并用实心；选中当前账号时是淡色按钮。
struct ClaudeSessionSyncSection: View {
    @ObservedObject var sync: AccountSync
    var target: Int?
    /// 放在可展开行下面时不再画自己的标题（标题和状态胶囊在那一行上），说明直接写出来。
    var showsHeader = true
    @State private var confirming = false
    @State private var showWhy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsHeader {
                HStack {
                    Label(L("会话同步"), systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: Theme.fontSize(12.5), weight: .semibold))
                    Spacer(minLength: 4)
                    ClaudeSessionSyncChip(sync: sync)
                }
            }
            switch sync.phase {
            case .idle: idleBody
            case .running(let step): runningBody(step)
            case .done(let copied, let backup): doneBody(copied, backup)
            case .failed(let msg): failedBody(msg)
            }
        }
    }

    @ViewBuilder
    private var idleBody: some View {
        if !sync.scriptAvailable {
            Text(L("没找到同步脚本 ~/.agents/bin/sync-claude-sessions"))
                .font(.system(size: Theme.fontSize(11.5))).foregroundStyle(Theme.warnOrange)
        } else {
            HStack(spacing: 8) {
                ForEach(Array(sync.rows.enumerated()), id: \.offset) { i, row in
                    if i > 0 { Text("·").foregroundStyle(Theme.tTertiary) }
                    AccountBadge(number: row.number, tint: Theme.claude, size: 15)
                    Text(L("%@ 个会话", "\(row.count)")).font(.num(Theme.fontSize(11.5), .semibold))
                }
            }
            .font(.system(size: Theme.fontSize(11.5)))
            .padding(.horizontal, showsHeader ? 0 : 2)
            if confirming {
                confirmBox
            } else {
                let pending = sync.pending ?? 0
                let title: String = {
                    if target != nil {
                        return pending > 0 ? L("同步 %@ 个会话，然后换到这个账号", "\(pending)") : L("换到这个账号")
                    }
                    return pending > 0 ? L("同步 %@ 个会话，然后去切换账号", "\(pending)") : L("同步会话，然后去切换账号")
                }()
                syncButton(title, solid: target != nil) {
                    withAnimation(Motion.expand) { confirming = true }
                }
                let why = Text(L("会先退出 Claude 桌面 App（正在跑的会话会中断），整夹备份后只复制缺的会话、不覆盖，完成后自动重新打开，再去登录另一个账号。"))
                    .font(.system(size: Theme.fontSize(10.5))).foregroundStyle(Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if showsHeader {
                    // 统一折叠组件：说明从按钮下面长开并裁切。
                    VStack(alignment: .leading, spacing: 0) {
                        Button { Disclosure.toggle($showWhy) } label: {
                            HStack(spacing: 4) {
                                Label(showWhy ? L("收起说明") : L("同步时会发生什么"), systemImage: "info.circle")
                                DisclosureChevron(open: showWhy, size: 8)
                            }
                            .font(.system(size: Theme.fontSize(10.5))).foregroundStyle(Theme.tTertiary)
                        }
                        .buttonStyle(.plain)
                        DisclosureReveal(open: showWhy) { why.padding(.top, 8) }
                    }
                } else {
                    why
                }
            }
        }
    }

    private var confirmBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("现在退出 Claude 并同步会话？")).font(.system(size: Theme.fontSize(12), weight: .semibold))
            Text(L("正在运行的 Claude 会话会中断。同步完成后会自动重新打开 Claude。"))
                .font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                smallButton(L("同步"), solid: true) {
                    withAnimation(Motion.expand) { confirming = false }
                    sync.start()
                }
                smallButton(L("取消"), solid: false) { withAnimation(Motion.expand) { confirming = false } }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.controlFill))
    }

    private func runningBody(_ step: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            stepRow(L("退出 Claude 桌面 App"), state: step > 0 ? 2 : 1)
            stepRow(L("整夹备份并复制缺失的会话"), state: step > 1 ? 2 : (step == 1 ? 1 : 0))
            stepRow(L("重新打开 Claude"), state: step == 2 ? 1 : 0)
        }
    }

    private func doneBody(_ copied: Int, _ backup: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            stepRow(copied == 0 ? L("两个账号的会话已一致") : L("已补齐 %@ 个会话", "\(copied)"), state: 2)
            Text(L("Claude 已重新打开，现在可以切换账号登录。"))
                .font(.system(size: Theme.fontSize(11.5))).foregroundStyle(Theme.tSecondary)
            HStack(spacing: 8) {
                smallButton(L("打开备份文件夹"), solid: false) { sync.openBackupFolder(backup) }
                smallButton(L("完成"), solid: false) { sync.reset() }
            }
        }
    }

    private func failedBody(_ msg: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(msg, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: Theme.fontSize(11.5))).foregroundStyle(Theme.warnOrange)
            smallButton(L("重试"), solid: false) { sync.reset() }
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

    /// 整行按钮：选中没登录的账号时实心（这时你多半就是要换过去），其余淡色。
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

/// 会话同步的状态胶囊：同步中 / 已完成 / 失败 / 不可用 / 待补齐 N / 两边一致。
struct ClaudeSessionSyncChip: View {
    @ObservedObject var sync: AccountSync

    var body: some View { statusChip }

    @ViewBuilder
    private var statusChip: some View {
        switch sync.phase {
        case .running: AccountChip(text: L("同步中"), color: Theme.warnOrange)
        case .done: AccountChip(text: L("已完成"), color: Theme.okGreen)
        case .failed: AccountChip(text: L("失败"), color: Theme.warnOrange)
        case .idle:
            if !sync.scriptAvailable {
                AccountChip(text: L("不可用"), color: Theme.warnOrange)
            } else if let pending = sync.pending, pending > 0 {
                AccountChip(text: L("待补齐 %@", "\(pending)"), color: Theme.warnOrange)
            } else if sync.pending != nil {
                AccountChip(text: L("两边一致"), color: Theme.okGreen)
            }
        }
    }
}
