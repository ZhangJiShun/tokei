import SwiftUI
import AppKit

/// 「账号」页：保存、切换 Codex 账号。切号只换 `~/.codex/auth.json`，Codex 重启后生效。
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return flag }
        set { lock.lock(); flag = newValue; lock.unlock() }
    }
}

@MainActor
final class CodexAccountsModel: ObservableObject {
    @Published private(set) var records: [CodexAccountRecord] = []
    @Published private(set) var liveID: String?
    @Published private(set) var hasLiveLogin = false
    @Published var message: String?
    @Published var isError = false

    private let store = CodexAccountStore()

    /// 仅供离屏截图：每个账号的额度和唤醒开关草图（逻辑还没做）。
    struct Draft { var fiveHour: Double; var week: Double; var wakeOn: Bool; var next: String }
    @Published private(set) var drafts: [String: Draft] = [:]
    @Published private(set) var readings: [String: CodexQuotaReading] = [:]
    @Published private(set) var staleIDs: Set<String> = []
    @Published private(set) var wake = CodexWakeupConfig()
    @Published var waking: String?
    @Published var adding = false
    @Published private(set) var devicePrompt: (url: String, code: String)?
    private let cancelFlag = CancelFlag()
    private var cancelAdd: Bool { cancelFlag.value }
    @Published var showHistory = false
    @Published var restarting = false
    @Published private(set) var needsRestart = false
    nonisolated(unsafe) static var sampleVariant: String?

    func reload() {
        if let variant = Self.sampleVariant { loadSample(variant); return }
        records = store.list()
        let live = store.liveIdentity()
        liveID = live?.id
        hasLiveLogin = store.liveAuthData() != nil
        readings = store.loadReadings()
        wake = store.loadWakeConfig()
    }

    /// 添加账号：在独立目录里登录，浏览器授权完成后自动保存。
    func addAccount() {
        guard !adding else { return }
        adding = true
        cancelFlag.value = false
        message = L("请在浏览器里完成授权…")
        isError = false
        let store = self.store, flag = cancelFlag
        Task {
            let outcome: Result<CodexAccountRecord, Error> = await Task.detached {
                Result { try store.addViaLogin(onPrompt: { url, code in
                    Task { @MainActor in self.showDevicePrompt(url: url, code: code) }
                }, cancel: { flag.value }) }
            }.value
            adding = false
            devicePrompt = nil
            switch outcome {
            case .success(let record):
                message = L("已添加 %@", record.email); isError = false
            case .failure:
                message = cancelAdd ? L("已取消添加") : L("没有拿到登录，请重试")
                isError = true
            }
            reload()
            await refreshQuotas()
        }
    }

    /// 设备码授权：把一次性代码复制到剪贴板，并打开授权网页。
    func showDevicePrompt(url: String, code: String) {
        devicePrompt = (url, code)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        if let link = URL(string: url) { NSWorkspace.shared.open(link) }
        message = L("在打开的网页里输入代码 %@（已复制），完成授权", code)
        isError = false
    }

    var cockpitAvailable: Bool { CodexAccountStore.cockpitAvailable() }

    /// 从 Cockpit Tools 导入已保存的 Codex 账号（只读它的数据，不改它）。
    func importFromCockpit() {
        run {
            let added = try self.store.importFromCockpit()
            if added.isEmpty { throw CodexAccountError.unknownAccount }
        } done: { L("已从 Cockpit 导入账号，Tokei 和 Cockpit 不要同时使用同一个账号") }
        Task { await refreshQuotas() }
    }

    func cancelAddAccount() { cancelFlag.value = true }

    func toggleWake(_ id: String) {
        store.setWake(id, enabled: !(wake.enabled[id] ?? false))
        wake = store.loadWakeConfig()
    }

    func nextWakeText(_ id: String) -> String {
        guard wake.enabled[id] == true else { return L("已关闭") }
        let next = CodexWakeup.nextRun(reading: readings[id], lastRun: wake.lastRunAt[id], now: Date())
        return next <= Date().addingTimeInterval(60) ? L("即将唤醒") : L("下次 %@", next.formatted(date: .omitted, time: .shortened))
    }

    /// 立即试跑一次（会真的发一句话，消耗一点额度）。
    func trialWake(_ id: String) {
        guard waking == nil else { return }
        waking = id
        let store = self.store
        Task {
            let record = await Task.detached { store.wake(id) }.value
            waking = nil
            message = record.ok ? L("已发送 “hi”，用时 %@ 秒", String(format: "%.1f", record.seconds))
                                : L("唤醒失败：%@", L(record.note ?? ""))
            isError = !record.ok
            reload()
            await refreshQuotas()
        }
    }

    /// 逐个账号读额度；读不到的沿用上次读数并标「读数过期」。
    func refreshQuotas() async {
        guard Self.sampleVariant == nil else { return }
        for record in records {
            guard let auth = store.authForQuota(record.id) else { continue }
            if let reading = await CodexAccountQuota.fetch(authData: auth) {
                store.saveReading(reading, for: record.id)
                readings[record.id] = reading
                staleIDs.remove(record.id)
            } else {
                staleIDs.insert(record.id)
            }
        }
    }

    var codexRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: CodexApp.bundleID).isEmpty }

    /// 重启 Codex 桌面版。没在运行就只是打开它。
    func restartCodex() {
        guard !restarting else { return }
        restarting = true
        Task { @MainActor in
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: CodexApp.bundleID)
            apps.forEach { $0.terminate() }
            for _ in 0..<40 where apps.contains(where: { !$0.isTerminated }) {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            if apps.contains(where: { !$0.isTerminated }) {
                message = L("Codex 没有退出，请手动退出后重试")
                isError = true
            } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: CodexApp.bundleID) {
                try? await NSWorkspace.shared.openApplication(at: url, configuration: .init())
                message = L("Codex 已重新打开")
                isError = false
                needsRestart = false
            }
            restarting = false
        }
    }

    private func loadSample(_ variant: String) {
        let now = Date()
        func rec(_ id: String, _ email: String, _ plan: String) -> CodexAccountRecord {
            CodexAccountRecord(id: id, email: email, plan: plan, chatgptAccountID: id,
                               label: nil, savedAt: now, lastRefresh: now)
        }
        records = [rec("a", "me@163.com", "plus"), rec("b", "work@example.com", "pro")]
        hasLiveLogin = true
        switch variant {
        case "unsaved":
            liveID = "zz"
            message = L("当前登录的账号还没保存，请先点「保存当前登录」")
            isError = true
        case "b":
            liveID = "a"
            drafts = [
                "a": Draft(fiveHour: 38, week: 61, wakeOn: true, next: "17:42"),
                "b": Draft(fiveHour: 0, week: 22, wakeOn: false, next: ""),
            ]
        default:
            liveID = "a"
            message = L("已切换到 %@，重启 Codex 后生效", "me@163.com")
        }
    }

    /// 当前登录是 ChatGPT 账号、但还没存档。
    var liveUnsaved: Bool { liveID != nil && !records.contains { $0.id == liveID } }

    func saveCurrent() {
        run { _ = try self.store.saveCurrent() } done: { L("已保存当前登录") }
    }

    func switchTo(_ record: CodexAccountRecord) {
        needsRestart = false
        run { try self.store.switchTo(record.id); self.needsRestart = true } done: {
            L("已切换到 %@，重启 Codex 后生效", record.email)
        }
    }

    func remove(_ record: CodexAccountRecord) {
        run { try self.store.remove(record.id) } done: { L("已删除 %@", record.email) }
    }

    private func run(_ action: () throws -> Void, done: () -> String) {
        do {
            try action()
            message = done()
            isError = false
        } catch let error as CodexAccountError {
            message = Self.text(for: error)
            isError = true
        } catch {
            message = error.localizedDescription
            isError = true
        }
        reload()
    }

    static func text(for error: CodexAccountError) -> String {
        switch error {
        case .noLiveLogin: return L("Codex 还没有登录，请先在 Codex 里登录")
        case .notChatGPTLogin: return L("当前不是 ChatGPT 账号登录（可能是 API Key），无法保存")
        case .unreadable: return L("读取登录文件失败")
        case .currentNotSaved: return L("当前登录的账号还没保存，请先点「保存当前登录」")
        case .unknownAccount: return L("找不到这个账号的存档")
        case .writeFailed: return L("写入失败，登录文件未改动")
        case .verifyFailed: return L("切换后核对不一致，可用 auth.json.tokei-bak 还原")
        }
    }
}

struct CodexAccountsView: View {
    @StateObject private var model = CodexAccountsModel()

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.cardSpacing) {
            HStack(spacing: 6) {
                Image(systemName: "person.2").foregroundStyle(Theme.codex)
                Text(L("Codex 账号"))
                    .font(.system(size: Theme.fontSize(13), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                Spacer()
            }
            if let message = model.message {
                HStack(spacing: 8) {
                    Text(message)
                        .font(.system(size: Theme.fontSize(11), weight: .medium))
                        .foregroundStyle(model.isError ? Theme.warnOrange : Theme.tSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if !model.isError, model.needsRestart {
                        AccountActionButton(icon: "arrow.clockwise", label: L("重启 Codex")) { model.restartCodex() }
                    }
                }
            }
            if model.liveUnsaved || !model.hasLiveLogin {
                Card(tint: Theme.codex) { saveBanner }
            }
            ForEach(model.records) { record in
                Card(tint: Theme.codex) { row(record) }
            }
            addRow
            if model.cockpitAvailable { importRow }
            if model.records.isEmpty && model.hasLiveLogin && !model.liveUnsaved {
                Text(L("当前登录不是 ChatGPT 账号，无法保存"))
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.tTertiary)
            }
        }
        .onAppear { model.reload() }
        .task { await model.refreshQuotas() }
    }

    private var importRow: some View {
        Button { model.importFromCockpit() } label: {
            HStack(spacing: 6) {
                Image(systemName: "square.and.arrow.down")
                Text(L("从 Cockpit Tools 导入"))
            }
            .font(.system(size: Theme.fontSize(11)))
            .foregroundStyle(Theme.tTertiary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
    }

    private var addRow: some View {
        Button {
            model.adding ? model.cancelAddAccount() : model.addAccount()
        } label: {
            HStack(spacing: 6) {
                if model.adding { ProgressView().controlSize(.small) } else { Image(systemName: "plus") }
                Text(model.adding ? L("等待授权…点击取消") : L("添加 Codex 账号"))
            }
            .font(.system(size: Theme.fontSize(12), weight: .medium))
            .foregroundStyle(Theme.tSecondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                    .strokeBorder(Theme.separator, style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var saveBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.hasLiveLogin ? L("当前登录的账号还没保存") : L("Codex 还没有登录"))
                .font(.system(size: Theme.fontSize(12), weight: .semibold))
                .foregroundStyle(Theme.tPrimary)
            Text(model.hasLiveLogin
                 ? L("保存后，以后可以一键切回这个账号。")
                 : L("先在 Codex 里登录一个账号，再回来保存。"))
                .font(.system(size: Theme.fontSize(11)))
                .foregroundStyle(Theme.tSecondary)
            if model.liveUnsaved {
                AccountActionButton(icon: "square.and.arrow.down", label: L("保存当前登录")) { model.saveCurrent() }
            }
        }
    }

    private func row(_ record: CodexAccountRecord) -> some View {
        let isCurrent = record.id == model.liveID
        return VStack(alignment: .leading, spacing: 0) {
            rowHeader(record, isCurrent: isCurrent)
            if let d = model.drafts[record.id] { draftDetail(d) }
            else if let r = model.readings[record.id] { realDetail(r, stale: model.staleIDs.contains(record.id)) }
            if model.drafts[record.id] == nil { wakeRow(record) }
        }
    }

    private func wakeRow(_ record: CodexAccountRecord) -> some View {
        let on = model.wake.enabled[record.id] == true
        return VStack(alignment: .leading, spacing: 6) {
            Divider().opacity(0.4).padding(.top, 10)
            HStack(spacing: 8) {
                Button { model.toggleWake(record.id) } label: { WakeSwitch(on: on) }.buttonStyle(.plain)
                Text(L("5 小时重置后自动唤醒"))
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.tSecondary)
                Spacer()
                Text(model.nextWakeText(record.id))
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tTertiary)
            }
            HStack(spacing: 8) {
                AccountActionButton(icon: "play", label: model.waking == record.id ? L("运行中…") : L("立即试跑")) {
                    model.trialWake(record.id)
                }
                if let last = model.wake.history.first(where: { $0.accountID == record.id }) {
                    Text((last.ok ? "✓ " : "✕ ") + last.at.formatted(date: .abbreviated, time: .shortened))
                        .font(.system(size: Theme.fontSize(10)))
                        .foregroundStyle(last.ok ? Theme.tTertiary : Theme.warnOrange)
                }
            }
        }
    }

    private func realDetail(_ r: CodexQuotaReading, stale: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if let five = r.fiveRemaining() { quotaLine(L("5 小时"), five, reset: resetText(r.fiveResetAt)) }
            if let week = r.weekRemaining() { quotaLine(L("每周"), week, reset: resetText(r.weekResetAt)) }
            if stale {
                Text(L("读数过期 · %@", r.fetchedAt.formatted(date: .omitted, time: .shortened)))
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.warnOrange)
            }
        }
        .padding(.top, 10)
        .opacity(stale ? 0.7 : 1)
    }

    private func resetText(_ date: Date?) -> String? {
        guard let date, date > Date() else { return L("窗口还没开始计时") }
        return L("%@ 重置", date.formatted(date: .omitted, time: .shortened))
    }

    private func draftDetail(_ d: CodexAccountsModel.Draft) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            quotaLine(L("5 小时"), d.fiveHour)
            quotaLine(L("每周"), d.week)
            Divider().opacity(0.4).padding(.top, 3)
            HStack(spacing: 8) {
                WakeSwitch(on: d.wakeOn)
                Text(L("5 小时重置后自动唤醒"))
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.tSecondary)
                Spacer()
                Text(d.wakeOn ? L("下次 %@", d.next) : L("已关闭"))
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tTertiary)
            }
        }
        .padding(.top, 10)
    }

    private func quotaLine(_ title: String, _ value: Double, reset: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.tSecondary)
                .frame(width: 40, alignment: .leading)
            MiniBar(value: value, tint: Theme.codex)
            Text("\(Int(value))%")
                .font(.system(size: Theme.fontSize(10.5), weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.tSecondary)
                .frame(width: 34, alignment: .trailing)
        }
            if let reset {
                Text(reset).font(.system(size: Theme.fontSize(9.5))).foregroundStyle(Theme.tTertiary).padding(.leading, 48)
            }
        }
    }

    private func rowHeader(_ record: CodexAccountRecord, isCurrent: Bool) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(record.label ?? record.email)
                        .font(.system(size: Theme.fontSize(12), weight: .semibold))
                        .foregroundStyle(Theme.tPrimary)
                        .lineLimit(1).truncationMode(.middle)
                    if let plan = record.plan { chip(plan.capitalized) }
                    if isCurrent { chip(L("当前"), tint: Theme.okGreen) }
                }
                if record.label != nil {
                    Text(record.email)
                        .font(.system(size: Theme.fontSize(10)))
                        .foregroundStyle(Theme.tTertiary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 4)
            if !isCurrent {
                AccountActionButton(icon: "arrow.left.arrow.right", label: L("切换")) { model.switchTo(record) }
            }
            AccountActionButton(icon: "trash", label: "") { confirmRemove(record) }
                .accessibilityLabel(L("删除"))
        }
    }

    private func chip(_ text: String, tint: Color = Theme.tSecondary) -> some View {
        Text(text)
            .font(.system(size: Theme.fontSize(9), weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 5).padding(.vertical, 1.5)
            .background(Capsule().fill(Theme.controlFill))
    }

    private func confirmRemove(_ record: CodexAccountRecord) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("删除 %@ 的存档？", record.email)
        alert.informativeText = L("只删除 Tokei 里保存的登录，不影响 Codex 当前登录。")
        alert.addButton(withTitle: L("删除"))
        alert.addButton(withTitle: L("取消"))
        if alert.runModal() == .alertFirstButtonReturn { model.remove(record) }
    }
}

private struct AccountActionButton: View {
    var icon: String
    var label: String
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: Theme.fontSize(10), weight: .semibold))
                if !label.isEmpty {
                    Text(label).font(.system(size: Theme.fontSize(11), weight: .medium))
                }
            }
            .foregroundStyle(hover ? Theme.tPrimary : Theme.tSecondary)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Capsule().fill(hover ? Theme.controlFillStrong : Theme.controlFill))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// 自绘开关：系统开关在离屏截图里画不出来，样式也和面板其余控件统一。
private struct WakeSwitch: View {
    var on: Bool
    var body: some View {
        Capsule()
            .fill(on ? Theme.okGreen : Theme.controlFillStrong)
            .frame(width: 30, height: 18)
            .overlay(alignment: on ? .trailing : .leading) {
                Circle().fill(.white).frame(width: 14, height: 14).padding(2)
                    .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
            }
    }
}
