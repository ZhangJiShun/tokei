import Foundation

/// 额外重置区块的「显示模型」（2026-12-01 通用卡片效果图 https://claude.ai/artifact/9kcxApLEeJZFc1MzN3z7rQ）。
///
/// 先算后画：状态（ResetFeed.Highlight / Phase）+ 过期 / 拉取失败 / 发卡类型，在这里一次算成界面要的全部文字和形态；
/// 工具卡里的重置区块、四家一览都只读它，不再各写各的文案。工具只决定颜色（`Tone.tool` 由界面换成工具色），
/// 所以四家和以后新增的来源长得完全一样。
struct ResetDisplay {
    /// 11 种状态，与效果图一一对应。
    enum Kind: Equatable {
        case loading, unavailable, idle
        case announcedTBD, announced, imminent
        case withinWindow, inProgress, overdue
        case landed, likely
        /// 截止型（2026-12-02 v6）：只知道「某时之前」，不倒计时、不算「重置中」。
        case deadline
        /// 准点型过了预计时间 6 小时还没确认、或截止型过了截止：灰色「待确认」，不再上标题栏和工具行。
        case unconfirmed
    }

    /// 颜色只有四种语义：工具色（有事）、绿（额度回来了）、橙（拉取出错）、灰（无事 / 过期）。
    enum Tone: Equatable { case tool, green, warn, muted }
    /// 主角大字的墨色：跟色调走 / 主文字色（等待确认，不确定）/ 次文字色（无事、过期）/ 淡绿（应已生效）。
    enum Ink: Equatable { case accent, primary, secondary, softGreen }

    /// 「宣布 → 开始 → 确认」三节点两段轨道。
    struct Track: Equatable {
        enum Node: Equatable { case off, on, dashed, waiting }
        enum Segment: Equatable { case fill(Double), dashed }
        struct Label: Equatable { var text: String; var happened: Bool }
        var nodes: [Node]          // 3 个
        var segments: [Segment]    // 2 段
        var flowing: Int?          // 哪一段在流光（临近 0、进行中 1）
        var nowMark: Double?       // 第二段上「现在」的位置
        var labels: [Label]        // 3 个
    }

    struct Banner: Equatable {
        var text: String
        var detail: String?
        var retryable: Bool
    }

    /// 卡片下面的说明（ⓘ 两行）：第一行引原帖 / 依据，第二行写结论。
    struct Reason: Equatable {
        var quote: String
        var conclusion: String?
    }

    /// 刚重置时同一家还有下一条预告：卡片里第二条、四家一览第二行（2026-12-02 v6 方案 A）。
    struct Next: Equatable {
        var title: String
        var isNew: Bool
        var line: String
        var detail: String?
        var sourceURL: URL?
    }

    var kind: Kind
    var tone: Tone
    var stale: Bool
    /// 标题行右侧状态胶囊的文字；四家一览右侧也用它。
    var chip: String
    /// 平时（无事 / 远期预告 / 过期）用灰底胶囊，有事才用工具色底。
    var calmChip: Bool
    var pulses: Bool
    var isNew: Bool
    var autoExpand: Bool
    var title: String?
    var audience: String?
    var sourceURL: URL?
    var big: String
    var small: String
    var ink: Ink
    var track: Track?
    var meta: String?
    var reason: Reason?
    var note: String?
    var banner: Banner?
    var footer: String
    /// 四家一览里名字下面那行小字。
    var subline: String?
    var next: Next?

    /// 「应已生效」在预计结束后多久内还单独展示（之后回到「暂无预告 · 最近 …」）。
    static let likelyWindow: TimeInterval = 24 * 3600

    static func make(_ monitor: ResetMonitor, board: ResetBoard = .shared, now: Date) -> Self {
        let stale = monitor.isStale(at: now)
        let banner = banner(monitor)
        guard let snapshot = monitor.snapshot else {
            let failed = monitor.lastFetchFailed
            return Self(kind: failed ? .unavailable : .loading, tone: failed ? .warn : .muted, stale: false,
                        chip: failed ? L("暂不可用") : L("读取中…"), calmChip: !failed, pulses: false, isNew: false,
                        autoExpand: failed, title: nil, audience: nil, sourceURL: nil,
                        big: failed ? L("暂不可用") : "", small: failed ? L("重置动态还没拉到") : "",
                        ink: .secondary, track: nil,
                        meta: failed ? L("AIHOT 恢复后自动补上，不影响额度数据") : nil,
                        reason: nil, note: nil, banner: banner,
                        footer: [L("AIHOT 整理 · 非官方"), Fmt.localTimeZoneCaption()].compactMap { $0 }.joined(separator: " · "),
                        subline: nil, next: nil)
        }
        let feed = snapshot.feed
        let highlights = monitor.highlights(at: now)
        let highlight = highlights.first
        let footer = footer(feed, stale: stale && !monitor.lastFetchFailed)

        // 先定状态和事件。
        var kind: Kind
        var event: ResetFeed.Event?
        var start: Date?
        var landedAt: Date?
        var localAt: Date?
        switch highlight {
        case .announced(let e, let s)?:
            event = e
            if e.timing == .deadline { kind = .deadline } else { kind = s == nil ? .announcedTBD : .announced; start = s }
        case .imminent(let e, let s)?: kind = .imminent; event = e; start = s
        case .deadlineSoon(let e, _)?: kind = .deadline; event = e
        case .active(let e)?:
            event = e
            switch e.phase(at: now) {
            case .inProgress: kind = .inProgress
            case .overdue: kind = .overdue
            default: kind = .withinWindow
            }
        case .landed(let e, let at, let local)?: kind = .landed; event = e; landedAt = at; localAt = local
        case nil:
            kind = .idle
            if let pending = feed.current, feed.isOverdueCapped(pending, at: now) {
                kind = .unconfirmed; event = pending
            } else if let last = feed.lastLanded, last.phase(at: now) == .likely,
               let end = last.window?.through, now.timeIntervalSince(end) < likelyWindow {
                kind = .likely; event = last
            }
        }

        let credit = event?.type == "reset_credit"
        let verb = credit ? L("发卡") : L("重置")
        let seen = highlight.map { board.hasSeen(monitor.source, $0) } ?? true

        var d = Self(kind: kind, tone: .tool, stale: stale, chip: "", calmChip: false, pulses: false,
                     isNew: false, autoExpand: false, title: event.map(ResetText.name), audience: event.flatMap(ResetText.audience),
                     sourceURL: event?.sourceURL, big: "", small: "", ink: .accent, track: nil, meta: nil,
                     reason: nil, note: nil, banner: banner, footer: footer, subline: nil, next: nil)
        if let event { (d.big, d.small) = ResetText.countdown(event, now: now) }

        switch kind {
        case .idle:
            let last = feed.lastLanded
            d.tone = .muted; d.calmChip = true; d.ink = .secondary
            d.chip = stale ? L("上次检查：暂无预告") : L("暂无预告")
            d.title = last.map { L("最近：%@", ResetText.name($0)) }
            d.audience = last.flatMap(ResetText.audience)
            d.sourceURL = last?.sourceURL
            d.big = L("暂无预告"); d.small = L("下一次尚未公布，不按固定周期猜")
            if let last {
                d.meta = [ResetText.lastLandedShort(last), ResetText.confirmation(last)].compactMap { $0 }.joined(separator: " · ")
                d.subline = L("最近 %@", ResetText.lastLandedShort(last))
            } else {
                d.meta = L("AIHOT 还没有这家的重置记录")
            }
        case .announcedTBD:
            d.chip = L("已宣布 · 时间待定"); d.calmChip = true
        case .announced:
            d.chip = L("下次 %@ 左右", ResetText.time(start!)); d.calmChip = true
        case .deadline:
            let end = event?.window?.through ?? now
            let soon = end.timeIntervalSince(now) < ResetFeed.imminentWindow
            d.chip = ResetText.deadline(end, now: now)
            d.calmChip = !soon; d.autoExpand = soon
            d.big = ResetText.deadline(end, now: now)
            d.small = soon ? L("截止还剩 %@", Fmt.remaining(Int(end.timeIntervalSince1970), now: now)) : L("官方没给具体时间")
        case .imminent:
            d.chip = L("%@ 后%@", Fmt.remaining(Int(start!.timeIntervalSince1970), now: now), verb)
            d.pulses = true; d.autoExpand = true
        case .withinWindow, .inProgress:
            d.chip = verb + L("中"); d.pulses = true; d.autoExpand = true
        case .overdue:
            d.chip = verb + L("中"); d.pulses = true; d.autoExpand = true
            d.big = L("进行中"); d.small = L("已过预计时间，等确认")
        case .unconfirmed:
            d.tone = .muted; d.calmChip = true; d.ink = .secondary
            d.chip = L("待确认"); d.big = L("待确认")
            d.small = event?.timing == .deadline ? L("已过截止时间，官方还没确认") : L("已过预计时间 6 小时，官方还没确认")
        case .landed:
            // 方案 A：中性字 + 小绿勾，不整块染绿。
            d.tone = .green; d.autoExpand = true; d.calmChip = true; d.ink = .primary
            d.chip = L("%@ 已%@", ResetText.clock(landedAt!), verb)
            if localAt != nil { d.small = L("你的周额度已提前恢复") }
        case .likely:
            d.tone = .green; d.calmChip = true; d.ink = .softGreen
            d.chip = L("应已生效")
        case .loading, .unavailable: break
        }

        if let event {
            if case .announced? = highlight { d.isNew = !seen }
            switch kind {
            case .landed:
                d.meta = ResetText.landedSources(event, local: localAt)
                d.subline = localAt != nil ? ResetText.landedSourcesShort(event) : ResetText.audience(event).map { $0 + L(" · 已确认") }
            case .likely:
                d.meta = ResetText.confirmation(event)
                d.subline = ResetText.audience(event).map { $0 + L(" · 未确认") }
            case .deadline:
                d.meta = ResetText.possibleWindow(event)
                let end = event.window?.through ?? now
                d.subline = end.timeIntervalSince(now) < ResetFeed.imminentWindow
                    ? L("时间不定 · 截止还剩 %@", Fmt.remaining(Int(end.timeIntervalSince1970), now: now))
                    : [stale ? L("上次记录") : nil, L("时间不定"), ResetText.audience(event)].compactMap { $0 }.joined(separator: " · ")
            default:
                d.meta = event.isConfirmed ? ResetText.confirmation(event) : ResetText.window(event)
                d.subline = ResetText.windowAndAudience(event, stale: stale)
            }
            d.reason = ResetText.reason(event, kind: kind)
            if credit { d.note = L("发卡后需自行使用，余额以 %@ 为准", monitor.source.productName) }
        }
        // 刚重置时还有下一条预告：一起说，先说已重置（方案 A）。
        if kind == .landed, let pending = feed.current, pending.id != event?.id,
           !feed.isOverdueCapped(pending, at: now) {
            let next = highlights.first { $0.event.id == pending.id }
            d.next = ResetText.next(pending, isNew: next.map { !board.hasSeen(monitor.source, $0) } ?? false, now: now)
        }
        d.track = track(kind, event: event, start: start, landedAt: landedAt, credit: credit, now: now)

        // 过期 / 拉取失败：一律灰，不说肯定的话。
        if stale {
            d.tone = .muted; d.calmChip = true; d.pulses = false; d.isNew = false
            d.ink = .secondary
            if kind != .idle, !d.small.isEmpty { d.small += L(" · 上次记录") }
            d.reason = nil
        }
        return d
    }

    // MARK: - 拼装细节

    private static func banner(_ monitor: ResetMonitor) -> Banner? {
        guard monitor.lastFetchFailed else { return nil }
        let text: String
        if monitor.snapshot == nil { text = L("重置动态暂不可用") }
        else if monitor.isRateLimited {
            text = monitor.lastFailure == .http(503) ? L("AIHOT 服务繁忙，稍后自动重试") : L("AIHOT 访问次数已达上限")
        }
        else { text = L("刷新失败，显示上次的记录") }
        let detail = (monitor.lastFailure == .http(503) && monitor.isRateLimited)
            ? L("来源暂时繁忙（HTTP 503），将按建议稍后自动恢复")
            : monitor.lastFailure.map(ResetText.failure)
        return Banner(text: text, detail: detail, retryable: !monitor.isRateLimited)
    }

    private static func footer(_ feed: ResetFeed, stale: Bool) -> String {
        let checked = feed.monitor?.lastVerifiedAt ?? feed.checkedAt
        return [checked.map { L("检查 %@", ResetText.time($0)) },
                stale ? L("超过 40 分钟未更新") : nil,
                L("AIHOT 整理 · 非官方"),
                Fmt.localTimeZoneCaption()].compactMap { $0 }.joined(separator: " · ")
    }

    /// 同一天只写时刻，跨天写「MM-dd HH:mm」。
    private static func short(_ date: Date, now: Date) -> String {
        Calendar.current.isDate(date, inSameDayAs: now) ? ResetText.clock(date) : ResetText.time(date)
    }

    private static func track(_ kind: Kind, event: ResetFeed.Event?, start: Date?, landedAt: Date?,
                              credit: Bool, now: Date) -> Track? {
        let begin = credit ? L("发卡") : L("开始")
        let finish = credit ? L("到账") : L("确认")
        let from = event?.window?.from ?? start
        let through = event?.window?.through
        // AIHOT 不给宣布时间，第一个节点只写「宣布」，不编造时刻。
        let announce = Track.Label(text: L("宣布"), happened: event != nil)
        let beginLabel = Track.Label(text: from.map { begin + " " + short($0, now: now) }
                                         ?? (kind == .announcedTBD ? begin + " " + L("待定") : begin),
                                     happened: [Kind.withinWindow, .inProgress, .overdue, .unconfirmed, .landed, .likely].contains(kind))
        let finishText: String = {
            switch kind {
            case .landed: return finish + " " + (landedAt.map { short($0, now: now) } ?? "")
            case .overdue, .unconfirmed: return finish + " " + L("等待中")
            case .likely: return finish + " " + L("未确认")
            default: return through.map { finish + " ~" + short($0, now: now) } ?? finish
            }
        }()
        let labels = [announce, beginLabel, Track.Label(text: finishText, happened: kind == .landed)]

        switch kind {
        case .loading, .unavailable: return nil
        case .idle:
            return Track(nodes: [.off, .off, .off], segments: [.fill(0), .fill(0)], flowing: nil, nowMark: nil,
                         labels: [Track.Label(text: L("宣布"), happened: false), Track.Label(text: begin, happened: false),
                                  Track.Label(text: finish, happened: false)])
        case .announcedTBD:
            return Track(nodes: [.on, .off, .off], segments: [.dashed, .fill(0)], flowing: nil, nowMark: nil, labels: labels)
        case .announced, .imminent:
            // 宣布时间未知：第一段按「离开始还有多久」画（24 小时内逐渐走满），只表达远近，不当精确进度。
            let left = (start ?? now).timeIntervalSince(now)
            let p = min(0.95, max(0.08, 1 - left / 86400))
            return Track(nodes: [.on, .off, .off], segments: [.fill(p), .fill(0)],
                         flowing: kind == .imminent ? 0 : nil, nowMark: nil, labels: labels)
        case .withinWindow, .inProgress:
            var p: Double?
            if let from, let through, through > from {
                p = min(1, max(0, now.timeIntervalSince(from) / through.timeIntervalSince(from)))
            }
            return Track(nodes: [.on, .on, .off], segments: [.fill(1), .fill(p ?? 0.3)], flowing: 1,
                         nowMark: p, labels: labels)
        case .overdue, .unconfirmed:
            return Track(nodes: [.on, .on, .waiting], segments: [.fill(1), .fill(1)], flowing: nil, nowMark: nil, labels: labels)
        case .deadline:
            // 截止型不画进度：只知道「之前」，画了反而像准点倒计时。
            return nil
        case .landed:
            return Track(nodes: [.on, .on, .on], segments: [.fill(1), .fill(1)], flowing: nil, nowMark: nil, labels: labels)
        case .likely:
            return Track(nodes: [.on, .on, .dashed], segments: [.fill(1), .fill(1)], flowing: nil, nowMark: nil, labels: labels)
        }
    }
}

// MARK: - 文案（卡片、一览共用）

enum ResetText {
    static func time(_ date: Date) -> String { Fmt.localTime(Int(date.timeIntervalSince1970)) }

    static func name(_ event: ResetFeed.Event) -> String {
        if event.type == "reset_credit" { return L("重置卡发放") }
        if let label = event.displayLabel, !label.isEmpty { return label }
        return event.type == "direct_reset" ? L("额度重置") : L("重置公告")
    }

    static func audience(_ event: ResetFeed.Event) -> String? {
        let text = event.presentation?.audienceZh ?? event.presentation?.scopeLabel
        return (text?.isEmpty ?? true) ? nil : text
    }

    /// 「预计 12-02 08:00 – 10:00」，同一天的结束时间只写时刻。
    static func window(_ event: ResetFeed.Event) -> String? {
        guard let window = event.window else { return nil }
        if let from = window.from {
            guard let through = window.through, through > from else { return L("预计 %@", time(from)) }
            let sameDay = Calendar.current.isDate(from, inSameDayAs: through)
            let end = sameDay ? clock(through) : time(through)
            return L("预计 %@ – %@", time(from), end)
        }
        if let through = window.through { return L("预计不晚于 %@", time(through)) }
        return nil
    }

    static func windowAndAudience(_ event: ResetFeed.Event, stale: Bool) -> String? {
        let parts = [stale ? L("上次记录") : nil, window(event), audience(event)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func clock(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    /// 「今天 14:19」「昨天 22:05」。
    static func dayTime(_ date: Date, now: Date) -> String {
        let day = Calendar.current.isDate(date, inSameDayAs: now) ? L("今天") : L("昨天")
        return day + " " + clock(date)
    }

    static func lastLandedShort(_ event: ResetFeed.Event) -> String {
        let action = event.type == "reset_credit" ? L("发重置卡") : L("重置")
        if let at = event.confirmedAt {
            let f = DateFormatter()
            f.dateFormat = "MM-dd"
            return f.string(from: at) + " " + action
        }
        if let day = event.occurredOn, day.count >= 10 { return String(day.suffix(5)) + " " + action }
        return action
    }

    static func confirmation(_ event: ResetFeed.Event) -> String? {
        if let confirmed = event.confirmedAt { return L("确认帖 %@ · 非精确到账时间", time(confirmed)) }
        if let day = event.occurredOn { return L("核实到账日期：%@（来源时区 UTC+8）", day) }
        if event.confirmationBasis == "receipt_review" { return L("来源已核实到账，具体日期未定") }
        if (event.presentation?.status ?? event.status) == "likely_completed" { return L("按预计时间应已生效，尚未确认") }
        return nil
    }

    static func activeTitle(_ event: ResetFeed.Event, now: Date) -> String {
        event.phase(at: now) == .overdue ? L("等待确认") : L("进行中")
    }

    /// 卡片里的主角大字 + 旁边的小字。
    static func countdown(_ event: ResetFeed.Event, now: Date) -> (String, String) {
        switch event.phase(at: now) {
        case .scheduled(let start):
            return (Fmt.remaining(Int(start.timeIntervalSince1970), now: now), L("后开始"))
        case .deadline(let end): return (deadline(end, now: now), L("官方没给具体时间"))
        case .withinWindow: return (L("进行中"), L("处于预计时段，等待确认"))
        case .inProgress: return (L("进行中"), L("等待完成确认"))
        case .overdue: return (L("等待确认"), L("已过预计时间"))
        case .awaitingTime: return (L("时间待定"), L("已宣布，等公布具体时间"))
        case .confirmed: return (event.type == "reset_credit" ? L("已发卡") : L("已重置"), L("以账户显示为准"))
        case .likely: return (L("应已生效"), L("尚未确认"))
        case .unknown: return (L("待核实"), L("请查看原帖"))
        }
    }

    /// 截止型的说法：同一天「16:00 前」，明天「明天 16:00 前」，再远「12-05 16:00 前」。
    static func deadline(_ end: Date, now: Date) -> String {
        let cal = Calendar.current
        if cal.isDate(end, inSameDayAs: now) { return L("%@ 前", clock(end)) }
        if let tomorrow = cal.date(byAdding: .day, value: 1, to: now), cal.isDate(end, inSameDayAs: tomorrow) {
            return L("明天 %@ 前", clock(end))
        }
        return L("%@ 前", time(end))
    }

    /// 「可能时段 今天 16:00 – 明天 16:00」；不知道开头时写「最晚 …」。
    static func possibleWindow(_ event: ResetFeed.Event) -> String? {
        guard let through = event.window?.through else { return nil }
        guard let from = event.window?.from, from < through else { return L("最晚 %@", time(through)) }
        let sameDay = Calendar.current.isDate(from, inSameDayAs: through)
        return L("可能时段 %@ – %@", time(from), sameDay ? clock(through) : time(through))
    }

    /// 刚重置的依据：「本机检测 12:46 · 官方确认帖 12:44」「本机检测 15:05 · 官方尚未发帖确认」。
    static func landedSources(_ event: ResetFeed.Event, local: Date?) -> String? {
        guard let local else { return confirmation(event) }
        let official = event.confirmedAt.map { L("官方确认帖 %@", clock($0)) } ?? L("官方尚未发帖确认")
        return L("本机检测 %@", clock(local)) + " · " + official
    }

    /// 四家一览的小字：「本机检测到额度恢复 · 官方 12:44 已确认」。
    static func landedSourcesShort(_ event: ResetFeed.Event) -> String {
        let official = event.confirmedAt.map { L("官方 %@ 已确认", clock($0)) } ?? L("官方尚未发帖")
        return L("本机检测到额度恢复") + " · " + official
    }

    /// 卡片下面 ⓘ 两行：第一行原帖 / 依据，第二行结论。
    static func reason(_ event: ResetFeed.Event, kind: ResetDisplay.Kind) -> ResetDisplay.Reason? {
        let quote = event.window?.reason.flatMap { $0.isEmpty ? nil : $0 }
        switch kind {
        case .withinWindow, .inProgress, .overdue:
            return .init(quote: L("等确认：官方发帖，或本机发现额度提前回满"), conclusion: L("哪个先到用哪个"))
        case .deadline:
            return .init(quote: quote ?? L("来源只给了截止时间"), conclusion: L("只知道截止时间 · 不倒计时"))
        case .announced, .imminent:
            guard let quote else { return nil }
            return .init(quote: quote, conclusion: L("时间明确，按准点倒计时"))
        case .announcedTBD:
            return quote.map { .init(quote: $0, conclusion: L("等公布具体时间")) }
        case .unconfirmed:
            return .init(quote: L("没等到官方确认，也没发现本机额度回满"), conclusion: L("以账户里显示的额度为准"))
        case .landed, .likely, .idle, .loading, .unavailable:
            return nil
        }
    }

    /// 刚重置时的「下一次」：一行时间，截止型再补一行可能时段。
    static func next(_ event: ResetFeed.Event, isNew: Bool, now: Date) -> ResetDisplay.Next {
        let line: String
        var detail: String?
        switch event.phase(at: now) {
        case .deadline(let end):
            line = deadline(end, now: now) + " · " + L("时间未定")
            detail = possibleWindow(event)
        case .scheduled(let start):
            line = L("预计 %@ 左右", time(start))
        case .awaitingTime, .unknown:
            line = L("时间待定")
        default:
            line = window(event) ?? L("进行中")
        }
        return .init(title: L("下一次：%@", name(event)), isNew: isNew, line: line, detail: detail, sourceURL: event.sourceURL)
    }

    static func failure(_ failure: ResetMonitor.Failure) -> String {
        switch failure {
        case .network(let code): return L("网络请求失败（%@），将自动重试", code)
        case .http(429), .http(566), .http(567): return L("AIHOT 访问次数已达上限，1 小时内自动恢复")
        case .http(let status): return L("来源返回 HTTP %@，将自动重试", status)
        case .invalidResponse: return L("来源响应无效，将自动重试")
        case .invalidData: return L("公告数据格式异常，将自动重试")
        }
    }
}
