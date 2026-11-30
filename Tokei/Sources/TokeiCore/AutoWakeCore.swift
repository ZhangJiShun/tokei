import Foundation

/// 自动唤醒的纯逻辑：解析 `claude -p "/usage"` 的输出，并决定「等 / 唤醒 / 记成功或失败」。
/// 不碰进程、文件、界面，方便单独编译测试。
public enum AutoWakeUsageParser {
    public struct Window: Equatable {
        public var usedPercent: Double?
        public var resetEpoch: Int?

        public init(usedPercent: Double? = nil, resetEpoch: Int? = nil) {
            self.usedPercent = usedPercent
            self.resetEpoch = resetEpoch
        }
    }

    public struct Reading: Equatable {
        public var session: Window?
        public var week: Window?
        /// 「Current week (Fable)」这类单个模型的周额度（对应界面上的「周 · Fable」）；没有这一行就是 nil。
        public var modelWeek: Window?
        public var notLoggedIn = false
        /// 只有一行「You are currently using your subscription…」抬头、没有任何窗口：
        /// 命令行读额度时被接口限流（429）或暂时不可用的样子。和「读不懂」分开，重试得更快。
        public var unavailable = false
        /// 认出了「Current session」或「Current week」行。认不出来时不能当成「窗口空闲」去唤醒。
        public var recognized = false

        public init(
            session: Window? = nil,
            week: Window? = nil,
            modelWeek: Window? = nil,
            notLoggedIn: Bool = false,
            unavailable: Bool = false,
            recognized: Bool = false
        ) {
            self.session = session
            self.week = week
            self.modelWeek = modelWeek
            self.notLoggedIn = notLoggedIn
            self.unavailable = unavailable
            self.recognized = recognized
        }
    }

    public static func parse(_ text: String, now: Date = Date()) -> Reading {
        var reading = Reading()
        let lower = text.lowercased()
        if lower.contains("not logged in") || lower.contains("please run /login") || lower.contains("run /login") {
            reading.notLoggedIn = true
            return reading
        }
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Current session:") {
                reading.session = window(from: line, now: now)
                reading.recognized = true
            } else if line.hasPrefix("Current week (all models):") {
                reading.week = window(from: line, now: now)
                reading.recognized = true
            } else if line.hasPrefix("Current week ("), line.contains("):") {
                reading.modelWeek = window(from: line, now: now)
            }
        }
        if !reading.recognized, lower.contains("subscription to power your claude code usage") {
            reading.unavailable = true
        }
        return reading
    }

    /// 发消息时返回流里的 `rate_limit_event`：带着当前 5 小时窗口和周窗口的重置时间与已用比例（小数 0～1）。
    /// 走的是发消息的接口，不受额度查询接口限流影响，所以唤醒后直接拿它确认新窗口。
    /// 唤醒消息被周额度挡回时的报错：「You've hit your weekly limit · resets 6pm (Asia/Taipei)」，取出重置时刻。
    public static func weeklyLimitReset(_ text: String, now: Date) -> Int? {
        guard let line = text.split(whereSeparator: \.isNewline)
            .map(String.init).first(where: { $0.lowercased().contains("weekly limit") }) else { return nil }
        guard let reset = window(from: line, now: now).resetEpoch, reset > Int(now.timeIntervalSince1970) else { return nil }
        return reset
    }

    public static func parseRateLimitEvent(_ text: String) -> Reading? {
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("{"), line.contains("rate_limit_event"),
                  let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["type"] as? String == "rate_limit_event",
                  let info = object["rate_limit_info"] as? [String: Any] else { continue }
            let windows = info["unifiedWindows"] as? [String: Any] ?? [:]
            func parse(_ key: String) -> Window? {
                guard let item = windows[key] as? [String: Any] else { return nil }
                let reset = (item["resetsAt"] as? NSNumber)?.intValue
                let used = (item["utilization"] as? NSNumber).map { number -> Double in
                    let value = number.doubleValue
                    return value <= 1 ? value * 100 : value
                }
                return reset == nil && used == nil ? nil : Window(usedPercent: used, resetEpoch: reset)
            }
            var reading = Reading()
            reading.session = parse("five_hour")
            reading.week = parse("seven_day")
            if reading.session == nil, info["rateLimitType"] as? String == "five_hour",
               let reset = (info["resetsAt"] as? NSNumber)?.intValue {
                reading.session = Window(usedPercent: nil, resetEpoch: reset)
            }
            guard reading.session != nil || reading.week != nil else { continue }
            reading.recognized = true
            return reading
        }
        return nil
    }

    private static func window(from line: String, now: Date) -> Window {
        var result = Window()
        if let match = firstMatch(#"(\d+(?:\.\d+)?)% used"#, in: line), let value = Double(match[1]) {
            result.usedPercent = value
        }
        guard let resetRange = line.range(of: "resets ") else { return result }
        var tail = String(line[resetRange.upperBound...])
        var zone = TimeZone.current
        if let open = tail.range(of: " (", options: .backwards), tail.hasSuffix(")") {
            let name = String(tail[open.upperBound...].dropLast())
            if let found = TimeZone(identifier: name) { zone = found }
            tail = String(tail[..<open.lowerBound])
        }
        result.resetEpoch = resetEpoch(from: tail, zone: zone, now: now)
        return result
    }

    private static let months = ["jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6,
                                 "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12]

    /// 「Oct 29 at 5:19pm」「Nov 3 at 6pm」「5:19pm」。
    public static func resetEpoch(from text: String, zone: TimeZone, now: Date) -> Int? {
        guard let time = firstMatch(#"(\d{1,2})(?::(\d{2}))?\s*([AaPp][Mm])"#, in: text),
              var hour = Int(time[1]) else { return nil }
        let minute = Int(time[2]) ?? 0
        let isPM = time[3].lowercased() == "pm"
        guard (1...12).contains(hour), (0..<60).contains(minute) else { return nil }
        hour = hour % 12 + (isPM ? 12 : 0)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var parts = calendar.dateComponents([.year, .month, .day], from: now)
        var hasDate = false
        if let date = firstMatch(#"([A-Za-z]{3})[a-z]*\.?\s+(\d{1,2})"#, in: text),
           let month = months[date[1].lowercased()], let day = Int(date[2]) {
            parts.month = month
            parts.day = day
            hasDate = true
        }
        parts.hour = hour
        parts.minute = minute
        parts.second = 0
        guard var result = calendar.date(from: parts) else { return nil }
        if hasDate {
            // 跨年：读到的日期比现在早很多，说明是明年。
            if result.timeIntervalSince(now) < -180 * 86400,
               let next = calendar.date(byAdding: .year, value: 1, to: result) { result = next }
        } else if result.timeIntervalSince(now) < -60,
                  let next = calendar.date(byAdding: .day, value: 1, to: result) {
            result = next
        }
        return Int(result.timeIntervalSince1970)
    }

    private static func firstMatch(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<match.numberOfRanges).map { index in
            let range = match.range(at: index)
            guard range.location != NSNotFound, let swiftRange = Range(range, in: text) else { return "" }
            return String(text[swiftRange])
        }
    }
}

public struct AutoWakeAccountState: Codable, Equatable {
    public enum Status: String, Codable {
        case unknown, active, idle, needsLogin, error
        /// 额度接口暂时读不到（被限流）。
        case limited
        /// 周额度已用尽：周额度重置前发消息也开不了新窗口，暂停唤醒，等重置后再唤醒。
        case weekFull
    }

    public var status: Status = .unknown
    public var email: String?
    /// 这个目录登录的账号所属组织（小写 UUID），用来把读到的额度记到对应账号上。
    public var orgId: String?
    public var nextCheck = 0
    /// 第一次看到窗口空闲的时刻（或已知窗口的结束时刻），从它起等满宽限期才唤醒。
    public var idleSince: Int?
    public var lastKnownReset: Int?
    public var lastCheckAt: Int?
    public var lastWakeAt: Int?
    public var lastWakeOK: Bool?
    public var lastWakeReset: Int?
    public var failCount = 0
    public var failureNotified = false
    /// 连续被限流的次数，用来逐步拉长重试间隔；读到正常数据就清零。
    public var limitedStreak = 0
    /// 周额度（全部模型）用尽、要到这个时刻才重置。在这之前不唤醒（发了也会失败，只会累计「连续失败」）。
    public var weekFullUntil: Int?

    public init(
        status: Status = .unknown,
        email: String? = nil,
        orgId: String? = nil,
        nextCheck: Int = 0,
        idleSince: Int? = nil,
        lastKnownReset: Int? = nil,
        lastCheckAt: Int? = nil,
        lastWakeAt: Int? = nil,
        lastWakeOK: Bool? = nil,
        lastWakeReset: Int? = nil,
        failCount: Int = 0,
        failureNotified: Bool = false,
        limitedStreak: Int = 0,
        weekFullUntil: Int? = nil
    ) {
        self.status = status
        self.email = email
        self.orgId = orgId
        self.nextCheck = nextCheck
        self.idleSince = idleSince
        self.lastKnownReset = lastKnownReset
        self.lastCheckAt = lastCheckAt
        self.lastWakeAt = lastWakeAt
        self.lastWakeOK = lastWakeOK
        self.lastWakeReset = lastWakeReset
        self.failCount = failCount
        self.failureNotified = failureNotified
        self.limitedStreak = limitedStreak
        self.weekFullUntil = weekFullUntil
    }
}

public enum AutoWakeAction: Equatable {
    case none
    case wake
    /// 本次读数之后需要通知用户（连续失败达到阈值）。
    case notifyFailure
}

public enum AutoWakePlanner {
    /// 窗口结束后等多久，没有新会话才唤醒。
    public static let grace = 120
    /// 唤醒后重试的间隔。
    public static let retryInterval = 15 * 60
    /// 连续失败多少次才通知。
    public static let notifyAfterFailures = 3
    public static let needsLoginRecheck = 30 * 60
    public static let unreadableRecheck = 15 * 60
    /// 被限流时：从 3 分钟起每次翻倍，最长 30 分钟；临近（或已过）窗口结束最长只退到 3 分钟，别耽误唤醒。
    public static let limitedBaseDelay = 3 * 60
    public static let limitedMaxDelay = 30 * 60
    public static let limitedNearWindow = 10 * 60

    public static func limitedDelay(streak: Int, nearWindowEnd: Bool) -> Int {
        if nearWindowEnd { return limitedBaseDelay }
        let doubled = limitedBaseDelay << max(0, min(streak - 1, 8))
        return min(doubled, limitedMaxDelay)
    }
    public static let weekFullRecheck = 30 * 60

    /// 周额度用尽、还没到重置时刻。
    public static func weekFull(_ state: AutoWakeAccountState, now: Int) -> Bool {
        (state.weekFullUntil ?? 0) > now
    }

    /// 从读数里记下周额度是否用尽：用到 100% 且重置在以后就记住重置时刻；读到没用满就清掉。
    public static func noteWeek(_ state: inout AutoWakeAccountState, reading: AutoWakeUsageParser.Reading?, now: Int) {
        guard let week = reading?.week, let used = week.usedPercent else { return }
        if used >= 100, let reset = week.resetEpoch, reset > now {
            state.weekFullUntil = reset
        } else if used < 100 {
            state.weekFullUntil = nil
        }
    }

    /// 周额度用尽时暂停：状态写「周额度已用尽」，下次检查在重置后 2 分钟（最多 30 分钟本地复查一次，
    /// 客户端那边先读到周额度已恢复时能早点接上；复查不读额度接口）。不唤醒、不记失败。
    public static func holdForWeek(_ state: AutoWakeAccountState, now: Int) -> AutoWakeAccountState {
        var state = state
        state.status = .weekFull
        let until = state.weekFullUntil ?? now
        state.nextCheck = min(until + grace, now + weekFullRecheck)
        return state
    }
    /// 窗口进行中也定期读一次额度，给账号页补上没在客户端登录的账号的读数。
    /// 窗口进行中、客户端没有这个账号新读数时：每 5 分钟做一次**本地**检查（看会话日志有没有动静），
    /// 有动静才真去问接口；没有动静，最多 30 分钟也问一次，发现你在别的设备或网页上用掉的额度。
    public static let activeCheckInterval = 5 * 60
    public static let idleRefreshInterval = 30 * 60

    /// 窗口进行中的下一次检查：客户端缓存已经有这个账号的新读数时，中途完全不查，只等窗口结束后 2 分钟。
    public static func activeNextCheck(reset: Int, now: Int, desktopCovers: Bool = false) -> Int {
        desktopCovers ? reset + grace : min(reset + grace, now + activeCheckInterval)
    }

    /// 到了检查时刻，要不要真的去问额度接口（额度接口按令牌限流，能不问就不问）。
    /// 窗口进行中：客户端有新读数就不问（到窗口结束才问）；否则「本机有 Claude 活动」或「离上次读已满 30 分钟」才问。
    /// 其余状态（空闲、限流、出错、没读过）一律照常读。
    public static func shouldRead(
        _ state: AutoWakeAccountState,
        now: Int,
        desktopCovers: Bool,
        activitySinceLastRead: Bool,
        force: Bool = false
    ) -> Bool {
        if force { return true }
        guard state.status == .active, let reset = state.lastKnownReset else { return true }
        if now >= reset + grace { return true }
        if desktopCovers { return false }
        if activitySinceLastRead { return true }
        return now - (state.lastCheckAt ?? 0) >= idleRefreshInterval
    }

    /// 窗口按已知信息已经结束超过宽限期：不必先读额度接口，直接发唤醒消息，用它的返回确认新窗口。
    /// 窗口其实已被你自己开了也没关系：这条消息只花约 800 token，不改变重置时间。
    public static func wakeDue(_ state: AutoWakeAccountState, now: Int) -> Bool {
        guard !weekFull(state, now: now) else { return false }
        guard state.status == .active, let reset = state.lastKnownReset else { return false }
        return now >= reset + grace
    }

    /// 读到一次额度之后：更新状态，并说明要不要唤醒。`force` 用于「立即测试」：空闲就直接唤醒，不等宽限期。
    public static func decide(
        _ old: AutoWakeAccountState,
        reading: AutoWakeUsageParser.Reading,
        now: Int,
        force: Bool = false,
        desktopCovers: Bool = false
    ) -> (state: AutoWakeAccountState, action: AutoWakeAction) {
        var state = old
        state.lastCheckAt = now

        if reading.notLoggedIn {
            state.status = .needsLogin
            state.nextCheck = now + needsLoginRecheck
            return (state, .none)
        }
        noteWeek(&state, reading: reading, now: now)
        if reading.unavailable, !reading.recognized {
            // 读不到额度、但已知周额度用尽：等周额度重置，别去唤醒。
            if !force, weekFull(state, now: now) {
                state.limitedStreak += 1
                return (holdForWeek(state, now: now), .none)
            }
            // 窗口已知还在进行中：限流只影响后台重试，不改变显示（仍是「窗口进行中」）。
            state.status = (state.lastKnownReset.map { $0 > now } ?? false) ? .active : .limited
            state.limitedStreak += 1
            let near = state.lastKnownReset.map { $0 - now <= limitedNearWindow } ?? true
            state.nextCheck = now + limitedDelay(streak: state.limitedStreak, nearWindowEnd: near)
            // 读不到额度、而按已知信息窗口早已结束（或从没读到过）：不干等，直接唤醒，发消息的返回自带窗口信息。
            let ended = state.lastKnownReset.map { $0 + grace <= now } ?? true
            return (state, ended ? .wake : .none)
        }
        guard reading.recognized else {
            state.status = .error
            state.nextCheck = now + unreadableRecheck
            return (state, .none)
        }
        state.limitedStreak = 0

        if let reset = reading.session?.resetEpoch, reset > now {
            state.status = .active
            state.idleSince = nil
            state.lastKnownReset = reset
            state.nextCheck = activeNextCheck(reset: reset, now: now, desktopCovers: desktopCovers)
            return (state, .none)
        }

        // 窗口空闲。宽限期从「已知窗口结束」或「第一次看到空闲」算起。
        let base: Int
        if let since = state.idleSince {
            base = since
        } else if let known = state.lastKnownReset, known <= now {
            base = known
        } else {
            base = now
        }
        state.idleSince = base
        state.status = .idle
        let allowAt = base + grace

        if !force && now < allowAt {
            state.nextCheck = allowAt
            return (state, .none)
        }
        if !force, weekFull(state, now: now) {
            return (holdForWeek(state, now: now), .none)
        }
        state.nextCheck = now + retryInterval
        return (state, .wake)
    }

    /// 唤醒命令跑完、等了一会儿再读额度之后：新窗口出现算成功，否则记一次失败。
    public static func afterWake(
        _ old: AutoWakeAccountState,
        commandSucceeded: Bool,
        reading: AutoWakeUsageParser.Reading?,
        now: Int
    ) -> (state: AutoWakeAccountState, action: AutoWakeAction) {
        var state = old
        state.lastWakeAt = now
        state.lastCheckAt = now
        noteWeek(&state, reading: reading, now: now)
        if commandSucceeded, let reading, let reset = reading.session?.resetEpoch, reset > now {
            state.lastWakeOK = true
            state.lastWakeReset = reset
            state.status = .active
            state.failCount = 0
            state.failureNotified = false
            state.idleSince = nil
            state.lastKnownReset = reset
            state.nextCheck = activeNextCheck(reset: reset, now: now)
            return (state, .none)
        }
        // 没开出新窗口、原因是周额度用尽：不算失败，暂停到周额度重置。
        if weekFull(state, now: now) {
            state.lastWakeOK = nil
            state.idleSince = nil
            return (holdForWeek(state, now: now), .none)
        }
        state.lastWakeOK = false
        state.failCount += 1
        state.nextCheck = now + retryInterval
        if state.failCount >= notifyAfterFailures, !state.failureNotified {
            state.failureNotified = true
            return (state, .notifyFailure)
        }
        return (state, .none)
    }
}
