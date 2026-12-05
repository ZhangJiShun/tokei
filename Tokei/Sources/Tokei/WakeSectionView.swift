import AppKit
import SwiftUI

// 通用的「自动唤醒 & 后台刷新」界面组件（替代原先各自的 AutoWakeCardBlock 与 CodexWakeCardBlock）。
// 收起态摘要、展开态状态文案与操作按钮全部来自 `TokeiCore.WakePresentationBuilder`，
// 从结构上消除假绿灯、过期藏按钮以及各工具之间展示漂移。

struct WakeDisplayItem: Identifiable {
    var target: WakeTargetDescriptor
    /// 多账号工具展示数字角标（①②…）；单账号工具（如 Codex）传 nil。
    var badgeNumber: Int?
    /// 优先显示外部已知邮箱，否则回退到调度器记录的邮箱。
    var email: String?
    var tint: Color
    /// 同一工具有几个不靠编号区分的目标（如 Antigravity 两组模型）时，收起态摘要里每个状态前的短名。
    var summaryTitle: String? = nil

    var id: WakeTargetID { target.id }
}

private func wakeToneColor(_ tone: WakeTone) -> Color {
    switch tone {
    case .ok: return Theme.okGreen
    case .warning: return Theme.warnOrange
    case .critical: return Theme.warnRed
    case .muted: return Theme.controlFillStrong
    }
}

private func wakeRowDotColor(_ tone: WakeTone, paused: Bool) -> Color {
    if paused { return Theme.controlFillStrong }
    switch tone {
    case .ok: return Theme.okGreen
    case .warning: return Theme.warnOrange
    case .critical: return Theme.warnRed
    case .muted: return Theme.tSecondary
    }
}

/// 轻量化说明文字。
struct WakeNote: View {
    var text: String
    var color: Color = Theme.tTertiary

    var body: some View {
        Text(text)
            .font(.system(size: Theme.fontSize(10)))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct WakeIconActionButton: View {
    var icon: String
    var tip: String
    var busy: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: Theme.fontSize(9), weight: .semibold))
                .foregroundStyle(Theme.tSecondary)
                .frame(width: 18, height: 18)
                .background(Circle().fill(Theme.controlFill))
                .opacity(busy ? 0.4 : 1)
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .tip(tip)
    }
}

struct WakeLoginButton: View {
    var title: String
    var action: () -> Void

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: Theme.fontSize(10.5), weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(Capsule().fill(Color.accentColor))
    }
}

/// 通用收起态摘要条：单账号显示「● 开 / 需重登 / 异常 / 关」，多账号显示「① ● 开 ② ● 需重登」。
struct WakeSummaryStrip: View {
    var items: [WakeDisplayItem]
    @ObservedObject private var orchestrator = WakeOrchestrator.shared

    var body: some View {
        let _ = orchestrator.revision
        let now = Int(Date().timeIntervalSince1970)
        HStack(spacing: 9) {
            ForEach(items) { item in
                let p = orchestrator.presentation(for: item.target, now: now)
                HStack(spacing: 4) {
                    if let badge = item.badgeNumber {
                        AccountBadge(number: badge, tint: item.tint, size: 14)
                    }
                    if let title = item.summaryTitle {
                        Text(title)
                            .font(.system(size: Theme.fontSize(11)))
                            .foregroundStyle(Theme.tTertiary)
                            .lineLimit(1)
                    }
                    Circle().fill(wakeToneColor(p.summaryTone)).frame(width: 6, height: 6)
                    Text(p.summaryLabel)
                        .font(.system(size: Theme.fontSize(11)))
                        .foregroundStyle(summaryTextColor(p.summaryTone))
                        .lineLimit(1)
                }
            }
        }
    }

    private func summaryTextColor(_ tone: WakeTone) -> Color {
        switch tone {
        case .critical: return Theme.warnRed
        case .warning: return Theme.warnOrange
        case .ok, .muted: return Theme.tSecondary
        }
    }
}

/// 单个目标账号的通用唤醒与凭据健康行。
struct WakeTargetRow: View {
    var item: WakeDisplayItem
    var showsIdentity: Bool = true
    @ObservedObject private var orchestrator = WakeOrchestrator.shared
    @Environment(\.maskPersonalInfo) private var mask
    @State private var copiedEmail = false

    private var toggleBinding: Binding<Bool> {
        Binding(
            get: { orchestrator.isAutoWakeEnabled(item.target.id) },
            set: { orchestrator.setAutoWakeEnabled(item.target.id, $0) }
        )
    }

    var body: some View {
        let _ = orchestrator.revision
        let now = Int(Date().timeIntervalSince1970)
        let state = orchestrator.state(for: item.target.id)
        let p = orchestrator.presentation(for: item.target, now: now)
        let isBusy = orchestrator.busy.contains(item.target.id)
        let hasLoginFile = orchestrator.hasLocalLogin(for: item.target)
        let resolvedEmail = (item.email?.isEmpty == false ? item.email : state.email)
        let isDisabled = p.statusKind == .pausedDisabled
        let leadingIndent: CGFloat = (showsIdentity && item.badgeNumber != nil) ? 23 : 0

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                if showsIdentity {
                    if let badge = item.badgeNumber {
                        let badgeTint = (p.action == .login) ? Theme.tTertiary : item.tint
                        AccountBadge(number: badge, tint: badgeTint, size: 16)
                    }
                    let titleText: String = {
                        if let resolvedEmail, !resolvedEmail.isEmpty {
                            return mask ? Privacy.mask(resolvedEmail) : resolvedEmail
                        }
                        if let badge = item.badgeNumber {
                            return L("账号 %@", "\(badge)")
                        }
                        return item.target.defaultLabel
                    }()
                    Text(titleText)
                        .font(.system(size: Theme.fontSize(11.5)))
                        .foregroundStyle(isDisabled || !p.canToggle ? Theme.tTertiary : Theme.tPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    HStack(spacing: 7) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: Theme.fontSize(11), weight: .semibold))
                            .foregroundStyle(Color.teal)
                        Text(L("自动唤醒"))
                            .font(.system(size: Theme.fontSize(12.5), weight: .semibold))
                    }
                }
                Spacer(minLength: 4)
                Toggle("", isOn: toggleBinding)
                    .toggleStyle(PanelSwitchStyle(compact: true))
                    .labelsHidden()
                    .disabled(!p.canToggle)
            }

            HStack(spacing: 6) {
                Circle()
                    .fill(wakeRowDotColor(p.rowTone, paused: isDisabled))
                    .frame(width: 6, height: 6)
                Text(statusLineText(p, state: state))
                    .font(.system(size: Theme.fontSize(10.5)))
                    .foregroundStyle(statusTextColor(p.rowTone, paused: isDisabled))
                    .lineLimit(2)
                Spacer(minLength: 4)
                if p.canTest {
                    WakeIconActionButton(
                        icon: "arrow.clockwise",
                        tip: orchestrator.mode(for: item.target.id) == .refreshOnly
                            ? L("立即刷新额度")
                            : L("立即测试"),
                        busy: isBusy
                    ) {
                        orchestrator.triggerNow(item.target.id)
                    }
                } else if p.action != .none, let resolvedEmail, !resolvedEmail.isEmpty, item.target.id.tool == "claude" {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(resolvedEmail, forType: .string)
                        copiedEmail = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { copiedEmail = false }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: copiedEmail ? "checkmark" : "doc.on.doc")
                                .font(.system(size: Theme.fontSize(9), weight: .semibold))
                            Text(copiedEmail ? L("已复制") : L("复制邮箱"))
                                .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                        }
                        .foregroundStyle(copiedEmail ? Theme.okGreen : Theme.tSecondary)
                        .padding(.horizontal, 7).padding(.vertical, 2.5)
                        .background(Capsule().fill(Theme.controlFill))
                    }
                    .buttonStyle(.plain)
                    .tip(L("复制这个账号的邮箱，方便登录时粘贴"))
                }
            }
            .padding(.leading, leadingIndent)

            if case .error(_, _, let summary) = p.statusKind, let summary, !summary.isEmpty {
                WakeNote(text: summary, color: Theme.warnRed.opacity(0.9))
                    .padding(.leading, leadingIndent)
            }

            if p.action != .none {
                actionStrip(action: p.action, email: resolvedEmail, hasLoginFile: hasLoginFile, isBusy: isBusy)
                    .padding(.leading, leadingIndent)
                    .padding(.top, 2)
            }
        }
    }

    @ViewBuilder
    private func actionStrip(action: WakePrimaryAction, email: String?, hasLoginFile: Bool, isBusy: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let note = actionNote(action) {
                WakeNote(text: note, color: Theme.tSecondary)
            }
            HStack(spacing: 8) {
                WakeLoginButton(title: actionButtonTitle(action)) {
                    orchestrator.openLoginTerminal(for: item.target, emailHint: email)
                }
                if action == .relogin && hasLoginFile {
                    Button {
                        orchestrator.verifyAuthNow(item.target.id)
                    } label: {
                        Text(isBusy ? L("验证中…") : L("已重登，验证"))
                            .font(.system(size: Theme.fontSize(10.5), weight: .medium))
                            .foregroundStyle(Theme.tPrimary)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Capsule().fill(Theme.controlFill))
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                }
            }
        }
    }

    private func actionNote(_ action: WakePrimaryAction) -> String? {
        let tool = item.target.id.tool
        switch action {
        case .none:
            return nil
        case .login:
            switch tool {
            case "claude": return L("首次需在独立命令行目录授权一次，不影响桌面版和其他账号。")
            case AntigravityWake.toolId: return L("首次需在终端运行 agy 用 Google 账号登录一次。")
            default: return L("首次需在终端运行 codex login，用的是你平时的 Codex 账号。")
            }
        case .relogin:
            switch tool {
            case "claude": return L("命令行登录约 30 天续一次；终端授权完成后会自动恢复额度刷新与唤醒。")
            case AntigravityWake.toolId: return L("Antigravity 命令行登录已失效；终端重新登录后点「已重登，验证」即可恢复。")
            default: return L("Codex 登录令牌已失效；终端重新登录后会自动恢复。")
            }
        case .renew(let days):
            return L("命令行登录还有 %@ 天到期，提前重新授权即可无缝续期。", "\(days)")
        }
    }

    private func actionButtonTitle(_ action: WakePrimaryAction) -> String {
        if let badge = item.badgeNumber {
            switch action {
            case .login: return L("登录账号 %@…", "\(badge)")
            case .relogin: return L("重新登录账号 %@…", "\(badge)")
            case .renew: return L("续期账号 %@…", "\(badge)")
            case .none: return ""
            }
        }
        let name = orchestrator.provider(for: item.target.id.tool)?.displayName ?? item.target.defaultLabel
        switch action {
        case .login: return L("登录 %@…", name)
        case .relogin: return L("重新登录 %@…", name)
        case .renew: return L("续期 %@…", name)
        case .none: return ""
        }
    }

    private func statusTextColor(_ tone: WakeTone, paused: Bool) -> Color {
        if paused { return Theme.tTertiary }
        switch tone {
        case .critical: return Theme.warnRed
        case .warning: return Theme.warnOrange
        case .ok, .muted: return Theme.tSecondary
        }
    }

    private func statusLineText(_ p: WakePresentation, state: WakeTargetState) -> String {
        let base: String
        switch p.statusKind {
        case .binaryMissing:
            switch item.target.id.tool {
            case "codex": base = L("没找到 codex 命令行")
            case AntigravityWake.toolId: base = L("没找到 agy 命令行")
            default: base = L("没找到 claude 命令行")
            }
        case .unconfigured:
            base = L("需要在命令行登录一次")
        case .authExpired:
            base = L("命令行登录已过期，请重新登录")
        case .authExpiringSoon(let days, let activeReset):
            if let activeReset {
                base = L("登录还剩 %@ 天到期 · %@ 重置", "\(days)", Fmt.resetOrTodayTime(activeReset))
            } else {
                base = L("命令行登录还剩 %@ 天到期", "\(days)")
            }
        case .pausedRefreshOnly(let activeReset):
            if let activeReset {
                base = L("已暂停自动唤醒 · 后台持续刷新额度（%@ 重置）", Fmt.resetOrTodayTime(activeReset))
            } else {
                base = L("已暂停自动唤醒 · 后台持续刷新未登录账号额度")
            }
        case .pausedDisabled:
            base = L("已暂停")
        case .weekFull(let until):
            base = L("周额度已用尽 · %@ 重置后自动唤醒", Fmt.resetOrTodayTime(until))
        case .active(let reset):
            base = L("窗口进行中 · %@ 重置", Fmt.resetOrTodayTime(reset))
        case .windowEndedWaiting:
            base = L("窗口已结束 · 等待唤醒")
        case .idleWaking:
            base = L("窗口空闲 · 即将唤醒")
        case .rateLimited:
            base = L("额度接口暂时限流，稍后自动重试")
        case .error(let failCount, let lastWakeAt, _):
            if let lastWakeAt, failCount > 0 {
                base = L("上次唤醒 %@ 没确认（连续失败 %@ 次）", Fmt.resetOrTodayTime(lastWakeAt), "\(failCount)")
            } else {
                base = L("读取失败，稍后自动重试")
            }
        case .checking:
            base = L("检查中…")
        }

        if p.showLastWake, state.lastWakeOK == true, let at = state.lastWakeAt {
            return base + " · " + L("上次唤醒 %@", Fmt.resetOrTodayTime(at))
        }
        return base
    }
}

/// 展开后的分组内容（服务任意工具：Claude 多账号 / Codex 单账号 / 未来新工具）。
struct WakeGroupBody: View {
    var toolId: String
    var items: [WakeDisplayItem]
    var note: String
    var tip: String? = nil
    @ObservedObject private var orchestrator = WakeOrchestrator.shared
    @AppStorage(AppPreferences.claudeBackgroundQuotaRefresh.name) private var bgRefresh = AppPreferences.claudeBackgroundQuotaRefresh.defaultValue

    var body: some View {
        let _ = orchestrator.revision
        // 「关唤醒时仍后台刷新额度」只管 Claude（见 `WakeOrchestrator.mode(for:)`）。
        let supportsBG = toolId == "claude" && orchestrator.provider(for: toolId)?.supportsBackgroundQuota == true
        VStack(alignment: .leading, spacing: 6) {
            AccountInsetGroup {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if index > 0 {
                        Rectangle().fill(Theme.separator).frame(height: 0.5)
                            .padding(.leading, item.badgeNumber != nil ? 23 : 0)
                    }
                    WakeTargetRow(item: item, showsIdentity: true).padding(.vertical, 9)
                }
                if supportsBG {
                    Rectangle().fill(Theme.separator).frame(height: 0.5)
                    HStack(spacing: 8) {
                        Text(L("关唤醒时仍后台刷新额度"))
                            .font(.system(size: Theme.fontSize(11)))
                            .foregroundStyle(Theme.tPrimary)
                            .tip(L("开启后，即使关闭某个账号的自动唤醒，Tokei 仍会每隔约 30 分钟只读刷新未登录账号的额度（不发消息、不花 token、不开新 5h 窗口）。"))
                        Spacer(minLength: 6)
                        Toggle("", isOn: $bgRefresh)
                            .toggleStyle(PanelSwitchStyle(compact: true))
                            .labelsHidden()
                            .fixedSize()
                    }
                    .padding(.vertical, 8)
                }
            }
            if !orchestrator.isBinaryFound(for: toolId),
               let msg = orchestrator.provider(for: toolId)?.missingBinaryMessage {
                WakeNote(text: msg, color: Theme.warnOrange).padding(.horizontal, 2)
            }
            let noteView = WakeNote(text: note, color: Theme.tTertiary).padding(.horizontal, 2)
            if let tip {
                noteView.tip(tip)
            } else {
                noteView
            }
        }
    }
}

/// 单账号 Claude 卡里的「自动唤醒」区（当本机只发现 1 个 Claude 账号时展示）。
struct ClaudeSingleWakeBlock: View {
    @ObservedObject private var orchestrator = WakeOrchestrator.shared

    var body: some View {
        let _ = orchestrator.revision
        let items = orchestrator.targets(for: "claude").map { target in
            WakeDisplayItem(
                target: target,
                badgeNumber: orchestrator.claudeDisplayNumber(for: target),
                email: orchestrator.state(for: target.id).email,
                tint: Theme.claude
            )
        }
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: Theme.fontSize(11), weight: .semibold))
                    .foregroundStyle(Color.teal)
                Text(L("自动唤醒"))
                    .font(.system(size: Theme.fontSize(12.5), weight: .semibold))
            }
            WakeGroupBody(
                toolId: "claude",
                items: items,
                note: L("窗口结束 2 分钟后没开新会话，自动发一条消息点着新窗口"),
                tip: L("只用本机的 Claude 命令行，每次约 800 token；登录约 30 天续一次，到期前会提前提醒。")
            )
        }
    }
}

/// Codex 卡底部的可折叠「自动唤醒」行（复用同一套通用组件，无重复逻辑）。
struct CodexWakeSection: View {
    var email: String?
    @Binding var expanded: Bool
    @ObservedObject private var orchestrator = WakeOrchestrator.shared

    var body: some View {
        let _ = orchestrator.revision
        let items = orchestrator.targets(for: "codex").map { target in
            WakeDisplayItem(target: target, badgeNumber: nil, email: email, tint: Theme.codex)
        }
        VStack(alignment: .leading, spacing: 0) {
            AccountDisclosureRow(icon: "clock.arrow.circlepath", iconColor: .teal, title: L("自动唤醒"),
                                 expanded: $expanded) {
                WakeSummaryStrip(items: items)
            }
            DisclosureReveal(open: expanded) {
                WakeGroupBody(
                    toolId: "codex",
                    items: items,
                    note: L("窗口结束 2 分钟后没开新会话，自动发一条消息点着新窗口"),
                    tip: L("窗口结束后等 2 分钟，你没用 Codex，就用本机的 codex 命令行发一句最短的话把新窗口点着，一直循环。这句话不写会话记录，不算进用量统计。")
                )
                .padding(.top, 4).padding(.bottom, 4)
            }
        }
    }
}

/// Antigravity 卡底部的可折叠「自动唤醒」行：Gemini、Claude · GPT 两组模型各一行，各自开关。
struct AntigravityWakeSection: View {
    @Binding var expanded: Bool
    @ObservedObject private var orchestrator = WakeOrchestrator.shared

    var body: some View {
        let _ = orchestrator.revision
        let items = orchestrator.targets(for: AntigravityWake.toolId).map { target in
            WakeDisplayItem(
                target: target,
                badgeNumber: nil,
                email: nil,
                tint: Theme.gemini,
                summaryTitle: AntigravityWakeGroup.from(target.id) == .gemini ? "Gemini" : "Claude · GPT"
            )
        }
        VStack(alignment: .leading, spacing: 0) {
            AccountDisclosureRow(icon: "clock.arrow.circlepath", iconColor: .teal, title: L("自动唤醒"),
                                 expanded: $expanded) {
                WakeSummaryStrip(items: items)
            }
            DisclosureReveal(open: expanded) {
                WakeGroupBody(
                    toolId: AntigravityWake.toolId,
                    items: items,
                    note: L("窗口结束 2 分钟后没开新会话，自动发一条消息点着新窗口"),
                    tip: L("两组模型各有自己的 5 小时窗口，分开唤醒。用本机的 agy 命令行和这一组最便宜的模型发一句最短的话，发完删掉这条会话，不算进用量统计。Claude · GPT 那组每次约用掉周额度的 0.4%，不需要可以单独关掉。")
                )
                .padding(.top, 4).padding(.bottom, 4)
            }
        }
    }
}

/// 账号页额度区下方的简洁诊断条：当读数过期/失效原因是后台登录过期时，直接指明原因并提供跳转按钮。
struct QuotaAuthDiagnosticBanner: View {
    var message: String
    var buttonTitle: String
    var action: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.warnOrange)
            Text(message)
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.warnOrange)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: action) {
                Text(buttonTitle)
                    .font(.system(size: Theme.fontSize(10), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                    .padding(.horizontal, 8).padding(.vertical, 3.5)
                    .background(Capsule().fill(Theme.controlFill))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 9).padding(.vertical, 6.5)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.warnOrange.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Theme.warnOrange.opacity(0.26), lineWidth: 0.5))
    }
}
