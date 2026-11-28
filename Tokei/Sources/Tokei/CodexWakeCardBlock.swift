import SwiftUI

/// 账号页 Codex 卡底部的「自动唤醒」（效果图 `~/Downloads/tokei-redesign-Codex自动唤醒-v1.html`）：
/// 收起是一行摘要（状态点 + 开 / 关 / 未就绪），点开是一个分组（邮箱 + 开关、状态 + 立即测试）+ 组下说明。
/// 和 Claude 卡那一行同一套组件；Codex 只有一个账号，所以没有编号角标。
struct CodexWakeRows: View {
    var email: String?
    @ObservedObject private var manager = CodexWakeManager.shared
    @AppStorage(CodexWakeManager.enabledKey) private var enabled = true
    @AppStorage("accountsCodexWakeExpanded") private var expanded = AccountsShot.expand

    var body: some View {
        let state = manager.state
        let loggedIn = manager.isLoggedIn
        let ready = loggedIn && manager.codexFound
        let line = statusLine(state, loggedIn: loggedIn)
        let paused = ready && !enabled
        VStack(alignment: .leading, spacing: 0) {
            AccountDisclosureRow(icon: "clock.arrow.circlepath", iconColor: .teal, title: L("自动唤醒"),
                                 expanded: $expanded) {
                let item = summary(state, ready: ready)
                HStack(spacing: 4) {
                    Circle().fill(item.color).frame(width: 6, height: 6)
                    Text(item.text).font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tSecondary)
                }
            }
            DisclosureReveal(open: expanded) {
                VStack(alignment: .leading, spacing: 6) {
                    AccountInsetGroup {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 7) {
                                Text(email ?? "Codex")
                                    .font(.system(size: Theme.fontSize(11.5)))
                                    .foregroundStyle(paused || !ready ? Theme.tTertiary : Theme.tPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                Toggle("", isOn: $enabled)
                                    .toggleStyle(PanelSwitchStyle(compact: true))
                                    .labelsHidden()
                                    .disabled(!ready)
                            }
                            HStack(spacing: 6) {
                                Circle().fill(paused ? Theme.controlFillStrong : line.color).frame(width: 6, height: 6)
                                Text(paused ? L("已暂停") : line.text)
                                    .font(.system(size: Theme.fontSize(10.5)))
                                    .foregroundStyle(paused ? Theme.tTertiary : Theme.tSecondary)
                                    .lineLimit(2)
                                Spacer(minLength: 4)
                                if ready {
                                    Button { manager.testNow() } label: {
                                        Image(systemName: "arrow.clockwise")
                                            .font(.system(size: Theme.fontSize(9), weight: .semibold))
                                            .foregroundStyle(Theme.tSecondary)
                                            .frame(width: 18, height: 18)
                                            .background(Circle().fill(Theme.controlFill))
                                            .opacity(manager.busy ? 0.4 : 1)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(manager.busy)
                                    .tip(L("立即测试"))
                                }
                            }
                            if !manager.codexFound {
                                note(L("没有找到 codex 命令行程序，请先安装 Codex CLI。"), Theme.warnOrange)
                            } else if !loggedIn {
                                note(L("Codex 命令行还没登录。点「登录」会打开终端运行 codex login，用的就是你平时的 Codex 账号。"),
                                     Theme.warnOrange)
                                Button(L("登录 Codex…")) { manager.openLoginTerminal() }
                                    .buttonStyle(.plain)
                                    .font(.system(size: Theme.fontSize(10.5), weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12).padding(.vertical, 5)
                                    .background(Capsule().fill(Color.accentColor))
                                    .padding(.top, 2)
                            }
                        }
                        .padding(.vertical, 9)
                    }
                    note(L("窗口结束 2 分钟后没开新会话，自动发一条消息点着新窗口"), Theme.tTertiary)
                        .padding(.horizontal, 2)
                        .tip(L("窗口结束后等 2 分钟，你没用 Codex，就用本机的 codex 命令行发一句最短的话把新窗口点着，一直循环。这句话不写会话记录，不算进用量统计。"))
                }
                .padding(.top, 4).padding(.bottom, 4)
            }
        }
    }

    private func note(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.system(size: Theme.fontSize(10)))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func summary(_ state: CodexWakeState, ready: Bool) -> (color: Color, text: String) {
        guard ready else { return (Theme.warnOrange, L("未就绪")) }
        guard enabled else { return (Theme.controlFillStrong, L("关")) }
        switch state.status {
        case .error: return (Theme.warnRed, L("开"))
        case .needsLogin, .weekFull: return (Theme.warnOrange, L("开"))
        case .unknown: return (Theme.tTertiary, L("开"))
        default: return (Theme.okGreen, L("开"))
        }
    }

    private func statusLine(_ state: CodexWakeState, loggedIn: Bool) -> (color: Color, text: String) {
        guard manager.codexFound else { return (Theme.warnOrange, L("没找到 codex 命令行")) }
        guard loggedIn else { return (Theme.warnOrange, L("需要在命令行登录一次")) }
        let now = Int(Date().timeIntervalSince1970)
        let base: (Color, String)
        switch state.status {
        case .active:
            if let reset = state.lastKnownReset, reset > now {
                base = (Theme.okGreen, L("窗口进行中 · %@ 重置", resetText(reset)))
            } else {
                base = (Theme.tSecondary, L("窗口已结束 · 等待唤醒"))
            }
        case .waiting: base = (Theme.tSecondary, L("窗口已结束 · 等待唤醒"))
        case .idle: base = (Theme.tSecondary, L("窗口空闲 · 即将唤醒"))
        case .weekFull:
            return (Theme.warnOrange, L("周额度已用尽 · %@ 重置后自动唤醒", resetText(state.weekFullUntil)))
        case .needsLogin: return (Theme.warnOrange, L("需要在命令行登录一次"))
        case .error:
            if state.lastWakeOK == false, let at = state.lastWakeAt {
                return (Theme.warnRed, L("上次唤醒 %@ 没确认（连续失败 %@ 次）", resetText(at), "\(state.failCount)"))
            }
            return (Theme.warnRed, L("读取失败，稍后自动重试"))
        case .unknown: return (Theme.tTertiary, L("检查中…"))
        }
        guard state.lastWakeOK == true, let at = state.lastWakeAt else { return base }
        return (base.0, base.1 + " · " + L("上次唤醒 %@", resetText(at)))
    }

    /// 今天的只写时间，别的日子带日期（同 Claude 那一行）。
    private func resetText(_ epoch: Int?) -> String {
        guard let epoch else { return "?" }
        let date = Date(timeIntervalSince1970: TimeInterval(epoch))
        if Calendar.current.isDateInToday(date) { return Fmt.hmFormatter.string(from: date) }
        return Fmt.reset(epoch)
    }
}
