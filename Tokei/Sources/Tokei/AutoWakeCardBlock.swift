import SwiftUI

/// 账号页 Claude 卡片里的「自动唤醒」一块：每个账号两行（邮箱 + 开关 / 状态）、上次唤醒与「立即测试」、登录入口。没有总开关：两个账号都关就等于关。
struct AutoWakeCardBlock: View {
    @ObservedObject private var manager = AutoWakeManager.shared
    @AppStorage(AutoWakeManager.accountEnabledKey(1)) private var account1 = true
    @AppStorage(AutoWakeManager.accountEnabledKey(2)) private var account2 = true
    @State private var choosingTest = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: Theme.fontSize(11), weight: .semibold))
                    .foregroundStyle(Color.teal)
                Text(L("自动唤醒"))
                    .font(.system(size: Theme.fontSize(12.5), weight: .semibold))
                    .tip(L("窗口结束后等 2 分钟，你没开新会话，就自动发一条最短的消息把新窗口点着，一直循环。只用本机的 Claude 命令行，每次约 800 token。"))
                Spacer(minLength: 4)
            }
            note(L("窗口结束 2 分钟后没开新会话，自动发一条消息点着新窗口"))
            if !manager.claudeFound {
                note(L("没有找到 claude 命令行程序，请先安装 Claude Code。"), color: Theme.warnOrange)
            }
            ForEach(AutoWakeManager.slots, id: \.self) { slot in accountRow(slot) }
            footer()
        }
    }

    private func binding(_ slot: Int) -> Binding<Bool> { slot == 1 ? $account1 : $account2 }

    private func note(_ text: String, color: Color = Theme.tTertiary) -> some View {
        Text(text)
            .font(.system(size: Theme.fontSize(10)))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 徽标数字跟账号页一致（设置里可对调编号）：按组织 ID 查，查不到才用目录序号。
    private func displayNumber(_ slot: Int) -> Int {
        guard let org = manager.state(slot).orgId,
              let number = ClaudeAccounts.load().accounts[org]?.number else { return slot }
        return number
    }

    private func accountRow(_ slot: Int) -> some View {
        let state = manager.state(slot)
        let loggedIn = manager.isLoggedInDir(slot)
        let line = statusLine(state, loggedIn: loggedIn)
        let paused = loggedIn && !binding(slot).wrappedValue
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                AccountBadge(number: displayNumber(slot), tint: loggedIn ? Theme.claude : Theme.tTertiary, size: 16)
                Text(state.email ?? L("账号 %@", "\(displayNumber(slot))"))
                    .font(.system(size: Theme.fontSize(11.5)))
                    .foregroundStyle(paused ? Theme.tTertiary : Theme.tPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Toggle("", isOn: binding(slot))
                    .toggleStyle(PanelSwitchStyle(compact: true))
                    .labelsHidden()
                    .disabled(!loggedIn)
            }
            HStack(spacing: 6) {
                Circle().fill(paused ? Theme.controlFillStrong : line.color).frame(width: 6, height: 6)
                Text(paused ? L("已暂停") : line.text)
                    .font(.system(size: Theme.fontSize(10.5)))
                    .foregroundStyle(paused ? Theme.tTertiary : Theme.tSecondary)
                    .lineLimit(2)
            }
            .padding(.leading, 23)
            if !loggedIn {
                note(L("这个账号还没在命令行登录过。点「登录」会打开终端，在 Tokei 自己的独立目录里登录，不影响客户端和其它账号。授权页用的是浏览器里登录的账号，要换号请用无痕窗口。"),
                     color: Theme.warnOrange)
                Button(L("登录账号 %@…", "\(displayNumber(slot))")) { manager.openLoginTerminal(slot) }
                    .buttonStyle(.plain)
                    .font(.system(size: Theme.fontSize(10.5), weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(Capsule().fill(Color.accentColor))
            }
        }
    }

    /// 上次唤醒 + 「立即测试」（不常用，放在最底下）。多于一个账号时点开选账号，选项在下面展开。
    @ViewBuilder
    private func footer() -> some View {
        let testable = AutoWakeManager.slots.filter { manager.isLoggedInDir($0) }
        let busy = !manager.busy.isEmpty
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                if let log = lastWakeLine() { note(log) }
                Spacer(minLength: 4)
                if !testable.isEmpty {
                    Button {
                        if testable.count == 1 { manager.testNow(testable[0]) }
                        else { withAnimation(Motion.expand) { choosingTest.toggle() } }
                    } label: {
                        Text(busy ? L("检查中…") : L("立即测试") + (testable.count > 1 ? (choosingTest ? " ▴" : " ▾") : ""))
                            .font(.system(size: Theme.fontSize(10), weight: .medium))
                            .foregroundStyle(Theme.tSecondary)
                            .fixedSize()
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
            }
            if choosingTest && testable.count > 1 {
                HStack(spacing: 6) {
                    ForEach(testable, id: \.self) { slot in
                        Button {
                            withAnimation(Motion.expand) { choosingTest = false }
                            manager.testNow(slot)
                        } label: {
                            HStack(spacing: 5) {
                                AccountBadge(number: displayNumber(slot), tint: Theme.claude, size: 14)
                                Text(L("账号 %@", "\(displayNumber(slot))"))
                                    .font(.system(size: Theme.fontSize(10.5), weight: .medium))
                                    .foregroundStyle(Theme.tPrimary)
                            }
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(Capsule().fill(Theme.controlFill))
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.top, 4)
    }

    private func statusLine(_ state: AutoWakeAccountState, loggedIn: Bool) -> (color: Color, text: String) {
        guard loggedIn else { return (Theme.warnOrange, L("需要在命令行登录一次")) }
        switch state.status {
        case .active:
            return (Theme.okGreen, L("窗口进行中 · %@ 重置", resetText(state.lastKnownReset)))
        case .idle:
            return (Theme.tSecondary, L("窗口空闲 · 即将唤醒"))
        case .needsLogin:
            return (Theme.warnOrange, L("需要在命令行登录一次"))
        case .error:
            return (Theme.warnRed, L("读取失败，稍后自动重试"))
        case .limited:
            // 窗口已知还在进行中就照常显示（旧版本存下来的「限流」状态也一样处理）。
            if let reset = state.lastKnownReset, reset > Int(Date().timeIntervalSince1970) {
                return (Theme.okGreen, L("窗口进行中 · %@ 重置", resetText(reset)))
            }
            return (Theme.tSecondary, L("额度接口暂时限流，稍后自动重试"))
        case .unknown:
            return (Theme.tTertiary, L("检查中…"))
        }
    }

    /// 今天的只写时间，别的日子带日期。
    private func resetText(_ epoch: Int?) -> String {
        guard let epoch else { return "?" }
        let date = Date(timeIntervalSince1970: TimeInterval(epoch))
        if Calendar.current.isDateInToday(date) {
            let f = DateFormatter()
            f.dateFormat = "HH:mm"
            return f.string(from: date)
        }
        return Fmt.reset(epoch)
    }

    private func lastWakeLine() -> String? {
        let candidates = AutoWakeManager.slots.compactMap { slot -> (Int, AutoWakeAccountState)? in
            let state = manager.state(slot)
            return state.lastWakeAt == nil ? nil : (slot, state)
        }
        guard let (slot, state) = candidates.max(by: { ($0.1.lastWakeAt ?? 0) < ($1.1.lastWakeAt ?? 0) }),
              let at = state.lastWakeAt else { return nil }
        let who = "\(displayNumber(slot))"
        if state.lastWakeOK == true {
            return L("上次唤醒 %@ · 账号 %@ · 新窗口已确认，%@ 重置", Fmt.reset(at), who, resetText(state.lastWakeReset))
        }
        return L("上次唤醒 %@ · 账号 %@ · 没有确认到新窗口（连续失败 %@ 次），会自动重试",
                 Fmt.reset(at), who, "\(state.failCount)")
    }
}
