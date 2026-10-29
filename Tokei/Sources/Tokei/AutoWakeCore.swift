import Foundation

/// 自动唤醒的纯逻辑：解析 `claude -p "/usage"` 的输出，并决定「等 / 唤醒 / 记成功或失败」。
/// 不碰进程、文件、界面，方便单独编译测试。
enum AutoWakeUsageParser {
    struct Window: Equatable {
        var usedPercent: Double?
        var resetEpoch: Int?
    }

    struct Reading: Equatable {
        var session: Window?
        var week: Window?
        var notLoggedIn = false
        /// 只有一行「You are currently using your subscription…」抬头、没有任何窗口：
        /// 命令行读额度时被接口限流（429）或暂时不可用的样子。和「读不懂」分开，重试得更快。
        var unavailable = false
        /// 认出了「Current session」或「Current week」行。认不出来时不能当成「窗口空闲」去唤醒。
        var recognized = false
    }

    static func parse(_ text: String, now: Date = Date()) -> Reading {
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
            }
        }
        if !reading.recognized, lower.contains("subscription to power your claude code usage") {
            reading.unavailable = true
        }
        return reading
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
    static func resetEpoch(from text: String, zone: TimeZone, now: Date) -> Int? {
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

struct AutoWakeAccountState: Codable, Equatable {
    enum Status: String, Codable {
        case unknown, active, idle, needsLogin, error
        /// 额度接口暂时读不到（被限流）。
        case limited
    }

    var status: Status = .unknown
    var email: String?
    /// 这个目录登录的账号所属组织（小写 UUID），用来把读到的额度记到对应账号上。
    var orgId: String?
    var nextCheck = 0
    /// 第一次看到窗口空闲的时刻（或已知窗口的结束时刻），从它起等满宽限期才唤醒。
    var idleSince: Int?
    var lastKnownReset: Int?
    var lastCheckAt: Int?
    var lastWakeAt: Int?
    var lastWakeOK: Bool?
    var lastWakeReset: Int?
    var failCount = 0
    var failureNotified = false
    /// 连续被限流的次数，用来逐步拉长重试间隔；读到正常数据就清零。
    var limitedStreak = 0
}

enum AutoWakeAction: Equatable {
    case none
    case wake
    /// 本次读数之后需要通知用户（连续失败达到阈值）。
    case notifyFailure
}

enum AutoWakePlanner {
    /// 窗口结束后等多久，没有新会话才唤醒。
    static let grace = 120
    /// 唤醒后重试的间隔。
    static let retryInterval = 15 * 60
    /// 连续失败多少次才通知。
    static let notifyAfterFailures = 3
    static let needsLoginRecheck = 30 * 60
    static let unreadableRecheck = 15 * 60
    /// 被限流时：从 3 分钟起每次翻倍，最长 30 分钟；临近（或已过）窗口结束最长只退到 3 分钟，别耽误唤醒。
    static let limitedBaseDelay = 3 * 60
    static let limitedMaxDelay = 30 * 60
    static let limitedNearWindow = 10 * 60

    static func limitedDelay(streak: Int, nearWindowEnd: Bool) -> Int {
        if nearWindowEnd { return limitedBaseDelay }
        let doubled = limitedBaseDelay << max(0, min(streak - 1, 8))
        return min(doubled, limitedMaxDelay)
    }
    static let weekFullRecheck = 30 * 60
    /// 窗口进行中也定期读一次额度，给账号页补上没在客户端登录的账号的读数。
    /// 窗口进行中、客户端没有这个账号新读数时：每 5 分钟做一次**本地**检查（看会话日志有没有动静），
    /// 有动静才真去问接口；没有动静，最多 30 分钟也问一次，发现你在别的设备或网页上用掉的额度。
    static let activeCheckInterval = 5 * 60
    static let idleRefreshInterval = 30 * 60

    /// 窗口进行中的下一次检查：客户端缓存已经有这个账号的新读数时，中途完全不查，只等窗口结束后 2 分钟。
    static func activeNextCheck(reset: Int, now: Int, desktopCovers: Bool = false) -> Int {
        desktopCovers ? reset + grace : min(reset + grace, now + activeCheckInterval)
    }

    /// 到了检查时刻，要不要真的去问额度接口（额度接口按令牌限流，能不问就不问）。
    /// 窗口进行中：客户端有新读数就不问（到窗口结束才问）；否则「本机有 Claude 活动」或「离上次读已满 30 分钟」才问。
    /// 其余状态（空闲、限流、出错、没读过）一律照常读。
    static func shouldRead(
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

    /// 读到一次额度之后：更新状态，并说明要不要唤醒。`force` 用于「立即测试」：空闲就直接唤醒，不等宽限期。
    static func decide(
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
        if reading.unavailable, !reading.recognized {
            state.status = .limited
            state.limitedStreak += 1
            let near = state.lastKnownReset.map { $0 - now <= limitedNearWindow } ?? true
            state.nextCheck = now + limitedDelay(streak: state.limitedStreak, nearWindowEnd: near)
            return (state, .none)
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
        if let week = reading.week, let used = week.usedPercent, used >= 100,
           let reset = week.resetEpoch, reset > now {
            state.nextCheck = min(reset, now + weekFullRecheck)
            return (state, .none)
        }
        state.nextCheck = now + retryInterval
        return (state, .wake)
    }

    /// 唤醒命令跑完、等了一会儿再读额度之后：新窗口出现算成功，否则记一次失败。
    static func afterWake(
        _ old: AutoWakeAccountState,
        commandSucceeded: Bool,
        reading: AutoWakeUsageParser.Reading?,
        now: Int
    ) -> (state: AutoWakeAccountState, action: AutoWakeAction) {
        var state = old
        state.lastWakeAt = now
        state.lastCheckAt = now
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
