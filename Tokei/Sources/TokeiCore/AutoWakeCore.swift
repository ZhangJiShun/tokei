import Foundation

/// Claude CLI 专用的纯解析模块：
/// 1. 解析 `claude auth status` 的 JSON（含 `loggedIn`、`email`、`orgId`、`loginExpiresAt`）；
/// 2. 解析 `claude -p "/usage"` 的文本输出与唤醒流里的 `rate_limit_event` / `weekly limit`；
/// 3. 转换为通用 `WakeCore` 类型（状态机、退避、通知、界面呈现全部复用 `WakeCore.swift`）。
public enum AutoWakeUsageParser {
    public struct Window: Equatable, Sendable {
        public var usedPercent: Double?
        public var resetEpoch: Int?

        public init(usedPercent: Double? = nil, resetEpoch: Int? = nil) {
            self.usedPercent = usedPercent
            self.resetEpoch = resetEpoch
        }
    }

    public struct Reading: Equatable, Sendable {
        public var session: Window?
        public var week: Window?
        /// 「Current week (Fable)」这类单个模型的周额度（对应界面上的「周 · Fable」）；没有这一行就是 nil。
        public var modelWeek: Window?
        public var notLoggedIn = false
        /// 只有一行「You are currently using your subscription…」抬头、没有任何窗口：
        /// 命令行读额度时被接口限流（429）或暂时不可用的样子。
        public var unavailable = false
        /// 认出了「Current session」或「Current week」行。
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

        public var asWakeQuotaReading: WakeQuotaReading {
            WakeQuotaReading(
                sessionUsed: session?.usedPercent,
                sessionReset: session?.resetEpoch,
                weekUsed: week?.usedPercent,
                weekReset: week?.resetEpoch,
                modelWeekUsed: modelWeek?.usedPercent,
                modelWeekReset: modelWeek?.resetEpoch,
                recognized: recognized,
                authExpired: notLoggedIn,
                unavailable: unavailable
            )
        }
    }

    /// 解析 `claude auth status` JSON：
    /// - 显式区分 `loggedIn == false`（过期/登出）与 JSON 解析失败（进程异常），绝不混为一谈；
    /// - 读取 `loginExpiresAt`（支持 ISO-8601 字符串与秒/毫秒时间戳），支持提前 3 天到期预警。
    public static func parseAuthStatus(
        _ text: String?,
        hasLocalLoginFile: Bool
    ) -> WakeAuthProbeResult {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .transientError("auth status 无输出")
        }
        // `claude auth status` 偶发在 JSON 外夹杂控制/换行字符，先取首个 `{` 到最后一个 `}` 区间。
        let payload: String
        if let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open <= close {
            payload = String(text[open...close])
        } else {
            if WakeAuthTextClassifier.isAuthFailure(text) {
                return hasLocalLoginFile ? .expired(reason: WakeAuthTextClassifier.sanitizeError(text)) : .unconfigured
            }
            return .transientError(WakeAuthTextClassifier.sanitizeError(text))
        }
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .transientError("auth status JSON 无法解析")
        }
        if let loggedIn = object["loggedIn"] as? Bool, !loggedIn {
            return hasLocalLoginFile ? .expired(reason: "命令行登录已到期，请重新登录") : .unconfigured
        }
        let email = (object["email"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let org = (object["orgId"] as? String).flatMap { raw -> String? in
            raw.range(of: #"^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$"#, options: .regularExpression) != nil
                ? raw.lowercased() : nil
        }
        let expiresAt = parseExpiry(object["loginExpiresAt"])
        if email != nil || (object["loggedIn"] as? Bool == true) {
            return .valid(email: email, accountId: org, expiresAt: expiresAt)
        }
        return .transientError("auth status 缺少登录状态字段")
    }

    /// 解析 `loginExpiresAt`：兼容 ISO-8601 字符串（带或不带小数秒）以及 Unix 秒/毫秒数字。
    public static func parseExpiry(_ raw: Any?) -> Int? {
        guard let raw, !(raw is NSNull) else { return nil }
        if let num = raw as? NSNumber {
            let value = num.doubleValue
            guard value.isFinite, value > 0 else { return nil }
            // 大于 1e12 视为毫秒时间戳。
            return value > 1_000_000_000_000 ? Int(value / 1000) : Int(value)
        }
        if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let direct = Double(trimmed), direct.isFinite, direct > 0 {
                return direct > 1_000_000_000_000 ? Int(direct / 1000) : Int(direct)
            }
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: trimmed) {
                return Int(date.timeIntervalSince1970)
            }
            let plain = ISO8601DateFormatter()
            plain.formatOptions = [.withInternetDateTime]
            if let date = plain.date(from: trimmed) {
                return Int(date.timeIntervalSince1970)
            }
        }
        return nil
    }

    public static func parse(_ text: String, now: Date = Date()) -> Reading {
        var reading = Reading()
        if WakeAuthTextClassifier.isAuthFailure(text) {
            reading.notLoggedIn = true
            return reading
        }
        let lower = text.lowercased()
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

    /// 唤醒消息被周额度挡回时的报错：「You've hit your weekly limit · resets 6pm (Asia/Taipei)」，取出重置时刻。
    public static func weeklyLimitReset(_ text: String, now: Date) -> Int? {
        guard let line = text.split(whereSeparator: \.isNewline)
            .map(String.init).first(where: { $0.lowercased().contains("weekly limit") }) else { return nil }
        guard let reset = window(from: line, now: now).resetEpoch, reset > Int(now.timeIntervalSince1970) else { return nil }
        return reset
    }

    /// 返回流里的 `rate_limit_event`：带着当前 5 小时窗口和周窗口的重置时间与已用比例（小数 0～1）。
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

    /// 返回流里的 result 行是成功（`is_error` 为 false）。
    public static func replySucceeded(_ text: String?) -> Bool {
        guard let text else { return false }
        for raw in text.split(whereSeparator: \.isNewline) where raw.contains("\"result\"") {
            guard let data = raw.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["type"] as? String == "result" else { continue }
            return object["is_error"] as? Bool == false
        }
        return false
    }

    /// 提取唤醒失败时的简洁脱敏原因。
    public static func failureReason(status: Int32?, text: String?) -> String {
        guard let text else { return "命令无输出（超时或未找到程序）" }
        let lines = text.split(whereSeparator: \.isNewline).map { String($0) }
        var hint = lines.last { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("{") } ?? ""
        if hint.isEmpty, let result = lines.last(where: { $0.contains("\"type\":\"result\"") || $0.contains("\"type\": \"result\"") }),
           let data = result.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = object["result"] as? String {
            hint = message
        }
        if hint.isEmpty {
            hint = status.map { "命令退出码 \($0)，未返回有效窗口信息" } ?? "命令无输出"
        }
        return WakeAuthTextClassifier.sanitizeError(hint)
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
