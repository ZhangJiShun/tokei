import SwiftUI

/// 账号页 Claude 卡片里的「自动唤醒」一块：每个账号两行（邮箱 + 开关 / 状态）、上次唤醒与「立即测试」、登录入口。没有总开关：两个账号都关就等于关。
struct AutoWakeCardBlock: View {
    @ObservedObject private var manager = AutoWakeManager.shared
    @AppStorage(AutoWakeManager.accountEnabledKey(1)) private var account1 = true
    @AppStorage(AutoWakeManager.accountEnabledKey(2)) private var account2 = true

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
                Text(paused ? L("已暂停") : statusText(line.text, state: state, loggedIn: loggedIn))
                    .font(.system(size: Theme.fontSize(10.5)))
                    .foregroundStyle(paused ? Theme.tTertiary : Theme.tSecondary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                if loggedIn {
                    Button { manager.testNow(slot) } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: Theme.fontSize(9), weight: .semibold))
                            .foregroundStyle(Theme.tSecondary)
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(Theme.controlFill))
                            .opacity(manager.busy.contains(slot) ? 0.4 : 1)
                    }
                    .buttonStyle(.plain)
                    .disabled(manager.busy.contains(slot))
                    .tip(L("立即测试"))
                }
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

    private func statusLine(_ state: AutoWakeAccountState, loggedIn: Bool) -> (color: Color, text: String) {
        guard loggedIn else { return (Theme.warnOrange, L("需要在命令行登录一次")) }
        switch state.status {
        case .active:
            // 记着的重置时间已经过了，说明窗口早结束了，别再写「进行中」。
            if let reset = state.lastKnownReset, reset <= Int(Date().timeIntervalSince1970) {
                return (Theme.tSecondary, L("窗口已结束 · 等待唤醒"))
            }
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
        case .weekFull:
            return (Theme.warnOrange, L("周额度已用尽 · %@ 重置后自动唤醒", resetText(state.weekFullUntil)))
        case .unknown:
            return (Theme.tTertiary, L("检查中…"))
        }
    }

    /// 今天的只写时间，别的日子带日期。
    private func resetText(_ epoch: Int?) -> String {
        guard let epoch else { return "?" }
        let date = Date(timeIntervalSince1970: TimeInterval(epoch))
        if Calendar.current.isDateInToday(date) {
            return Fmt.hmFormatter.string(from: date)
        }
        return Fmt.reset(epoch)
    }

    /// 状态后面接这个账号自己的「上次唤醒」。失败时才写出失败次数。
    private func statusText(_ base: String, state: AutoWakeAccountState, loggedIn: Bool) -> String {
        // 周额度用尽时不接「上次唤醒没确认」：那是在等周额度，不是唤醒出了问题。
        guard loggedIn, state.status != .weekFull, let at = state.lastWakeAt else { return base }
        let when = resetText(at)
        if state.lastWakeOK == true { return base + " · " + L("上次唤醒 %@", when) }
        return base + " · " + L("上次唤醒 %@ 没确认（连续失败 %@ 次）", when, "\(state.failCount)")
    }
}
