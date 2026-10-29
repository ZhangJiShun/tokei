import SwiftUI

/// 设置页「自动唤醒」分组里的内容：总开关、每个账号一行（状态 + 开关）、上次唤醒、登录入口。
struct AutoWakeSettingsBody: View {
    @ObservedObject private var manager = AutoWakeManager.shared
    @AppStorage(AutoWakeManager.enabledKey) private var enabled = true
    @AppStorage(AutoWakeManager.accountEnabledKey(1)) private var account1 = true
    @AppStorage(AutoWakeManager.accountEnabledKey(2)) private var account2 = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(L("自动唤醒 Claude 窗口"))
                    .font(.system(size: Theme.fontSize(12)))
                    .foregroundStyle(Theme.tPrimary)
                Spacer(minLength: 8)
                Toggle("", isOn: $enabled).toggleStyle(PanelSwitchStyle()).labelsHidden()
            }
            .padding(.vertical, 4)
            note(L("5 小时窗口从「第一条消息」才开始计时。默认开启：窗口结束后等 2 分钟，你没开新会话，就自动发一条最短的消息把新窗口点着，一直循环。只用本机的 Claude 命令行，每次约 800 token。"))

            if !manager.claudeFound {
                note(L("没有找到 claude 命令行程序，请先安装 Claude Code。"), color: Theme.warnOrange)
            }

            ForEach(AutoWakeManager.slots, id: \.self) { slot in
                Rectangle().fill(Theme.separator).frame(height: 0.5)
                accountRow(slot)
            }
        }
        .onAppear { manager.refreshStatuses() }
    }

    private func binding(_ slot: Int) -> Binding<Bool> { slot == 1 ? $account1 : $account2 }

    private func note(_ text: String, color: Color = Theme.tSecondary) -> some View {
        Text(text)
            .font(.system(size: Theme.fontSize(9.5)))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func accountRow(_ slot: Int) -> some View {
        let state = manager.state(slot)
        let line = statusLine(state)
        let loggedIn = manager.isLoggedInDir(slot)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                AccountBadge(number: slot, tint: loggedIn ? Theme.tPrimary.opacity(0.55) : Theme.tTertiary, size: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(state.email ?? L("账号 %@", "\(slot)"))
                        .font(.system(size: Theme.fontSize(12)))
                        .foregroundStyle(Theme.tPrimary)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Circle().fill(line.color).frame(width: 6, height: 6)
                        Text(line.text)
                            .font(.system(size: Theme.fontSize(10)))
                            .foregroundStyle(Theme.tSecondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                Toggle("", isOn: binding(slot))
                    .toggleStyle(PanelSwitchStyle())
                    .labelsHidden()
                    .disabled(!loggedIn)
            }
            if !loggedIn {
                note(L("这个账号还没在命令行登录过。点「登录」会打开终端，在 Tokei 自己的独立目录里登录，不影响客户端和其它账号。授权页用的是浏览器里登录的账号，要换号请用无痕窗口。"),
                     color: Theme.warnOrange)
                HStack {
                    Button(L("登录账号 %@…", "\(slot)")) { manager.openLoginTerminal(slot) }
                        .buttonStyle(.plain)
                        .font(.system(size: Theme.fontSize(10), weight: .semibold))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.controlFill))
                    Spacer()
                }
            } else {
                if let log = lastWakeLine(state) { note(log) }
                HStack(spacing: 6) {
                    Button(manager.busy.contains(slot) ? L("检查中…") : L("立即测试")) { manager.testNow(slot) }
                        .buttonStyle(.plain)
                        .font(.system(size: Theme.fontSize(10), weight: .medium))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.controlFill))
                        .disabled(manager.busy.contains(slot))
                    if manager.busy.contains(slot) { ProgressView().controlSize(.mini) }
                    Spacer()
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func statusLine(_ state: AutoWakeAccountState) -> (color: Color, text: String) {
        switch state.status {
        case .active:
            return (Theme.okGreen, L("窗口进行中 · %@ 重置", Fmt.reset(state.lastKnownReset)))
        case .idle:
            return (Theme.tSecondary, L("窗口空闲 · 即将唤醒"))
        case .needsLogin:
            return (Theme.warnOrange, L("需要在命令行登录一次"))
        case .error:
            return (Theme.warnRed, L("读取失败，稍后自动重试"))
        case .unknown:
            return (Theme.tTertiary, L("检查中…"))
        }
    }

    private func lastWakeLine(_ state: AutoWakeAccountState) -> String? {
        guard let at = state.lastWakeAt else { return nil }
        if state.lastWakeOK == true {
            return L("上次唤醒 %@ · 新窗口已确认，%@ 重置", Fmt.reset(at), Fmt.reset(state.lastWakeReset))
        }
        return L("上次唤醒 %@ · 没有确认到新窗口（连续失败 %@ 次），会自动重试",
                 Fmt.reset(at), "\(state.failCount)")
    }
}
