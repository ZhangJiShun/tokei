import AppKit
import Foundation
import SwiftUI

// 「账号」页：Claude 桌面版按账号分开存会话列表，切号后另一个账号的会话在左侧列表里看不到。
// 同步 = 调用 ~/.agents/bin/sync-claude-sessions（只复制缺的会话、不覆盖、先整夹备份）。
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
    /// 每个账号文件夹里的会话数（按账号文件夹名排序）。
    @Published private(set) var counts: [Int] = []

    static let scriptPath = NSHomeDirectory() + "/.agents/bin/sync-claude-sessions"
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
            let c = Self.sessionCounts()
            pending = out.ok ? n : nil
            counts = c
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
            counts = Self.sessionCounts()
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

    nonisolated static func sessionCounts() -> [Int] {
        let fm = FileManager.default
        guard let accts = try? fm.contentsOfDirectory(atPath: sessionsRoot).sorted() else { return [] }
        return accts.map { a in
            let acct = sessionsRoot + "/" + a
            let orgs = (try? fm.contentsOfDirectory(atPath: acct)) ?? []
            return orgs.reduce(0) { sum, o in
                let files = (try? fm.contentsOfDirectory(atPath: acct + "/" + o)) ?? []
                return sum + files.filter { $0.hasPrefix("local_") && $0.hasSuffix(".json") }.count
            }
        }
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

/// 「账号」页：Claude 账号状态 + 会话同步。
struct AccountsPageView: View {
    @ObservedObject var store: Store
    @StateObject private var sync = AccountSync()

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.cardSpacing + 2) {
            accountsCard
            syncSection
        }
        .onAppear { sync.refresh() }
    }

    @ViewBuilder
    private var accountsCard: some View {
        let accounts = (store.usage?.claude.accounts ?? []).sorted { $0.number < $1.number }
        Card(tint: Theme.claude) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(L("Claude 账号")).font(.system(size: Theme.fontSize(14), weight: .semibold))
                    Spacer()
                    Text(L("读自本机缓存")).font(.system(size: Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.tTertiary)
                }
                if accounts.isEmpty {
                    Text(L("只读到一个账号；登录第二个账号后这里会列出两个。"))
                        .font(.system(size: Theme.fontSize(11.5)))
                        .foregroundStyle(Theme.tSecondary)
                }
                ForEach(accounts) { a in
                    HStack(spacing: 9) {
                        AccountBadge(number: a.number, tint: Theme.claude, size: 17)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(L("账号 %@", "\(a.number)")).font(.system(size: Theme.fontSize(13)))
                            if let u = a.q_updated {
                                Text(L("读于") + " · " + Fmt.reset(u))
                                    .font(.num(Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
                            }
                        }
                        Spacer(minLength: 6)
                        Text(a.live ? L("当前登录") : L("未登录"))
                            .font(.system(size: Theme.fontSize(11)))
                            .foregroundStyle(a.live ? Theme.okGreen : Theme.warnOrange)
                        remain(a.q5, label: "5h")
                        remain(a.q7, label: L("周"))
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private func remain(_ used: Double?, label: String) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(used.map { "\(max(0, 100 - Int($0.rounded())))%" } ?? "—")
                .font(.num(Theme.fontSize(13), .semibold))
            Text(label + " " + L("剩余")).font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tTertiary)
        }
        .frame(width: 54, alignment: .trailing)
    }

    private var syncSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("会话同步")).font(.system(size: Theme.fontSize(14), weight: .semibold))
                .padding(.horizontal, 4)
            Card(tint: Theme.accent) {
                VStack(alignment: .leading, spacing: 10) {
                    switch sync.phase {
                    case .idle: idleBody
                    case .running(let step): runningBody(step)
                    case .done(let copied, let backup): doneBody(copied, backup)
                    case .failed(let msg): failedBody(msg)
                    }
                }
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
                ForEach(Array(sync.counts.enumerated()), id: \.offset) { i, n in
                    stat("\(n)", L("账号 %@ 的会话", "\(i + 1)"), Theme.tPrimary)
                }
                stat(sync.pending.map(String.init) ?? "—", L("待补齐"),
                     (sync.pending ?? 0) > 0 ? Theme.warnOrange : Theme.okGreen)
            }
            primaryButton(L("同步会话，然后去切换账号")) { confirmAndStart() }
            Text(L("会先退出 Claude 桌面 App（正在跑的会话会中断），整夹备份后只复制缺的会话、不覆盖，完成后自动重新打开，再去登录另一个账号。"))
                .font(.system(size: Theme.fontSize(10.5))).foregroundStyle(Theme.tTertiary)
        }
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
            HStack {
                settingsLikeButton(L("打开备份文件夹")) { sync.openBackupFolder(backup) }
                settingsLikeButton(L("完成")) { sync.reset() }
            }
        }
    }

    private func failedBody(_ msg: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(msg, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: Theme.fontSize(11.5))).foregroundStyle(Theme.warnOrange)
            primaryButton(L("重试")) { sync.reset() }
        }
    }

    private func stat(_ value: String, _ caption: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).font(.num(Theme.fontSize(22), .semibold)).foregroundStyle(color)
            Text(caption).font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.controlFill))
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

    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: Theme.fontSize(12.5), weight: .semibold))
                .foregroundStyle(Theme.onAccent)
                .frame(maxWidth: .infinity).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.accent))
        }
        .buttonStyle(.plain)
    }

    private func settingsLikeButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: Theme.fontSize(11), weight: .medium))
                .foregroundStyle(Theme.tPrimary)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(Theme.controlFill))
        }
        .buttonStyle(.plain)
    }

    private func confirmAndStart() {
        let alert = NSAlert()
        alert.messageText = L("现在退出 Claude 并同步会话？")
        alert.informativeText = L("正在运行的 Claude 会话会中断。同步完成后会自动重新打开 Claude。")
        alert.addButton(withTitle: L("同步"))
        alert.addButton(withTitle: L("取消"))
        if alert.runModal() == .alertFirstButtonReturn { sync.start() }
    }
}
