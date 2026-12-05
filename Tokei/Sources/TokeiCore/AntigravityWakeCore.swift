import Foundation

/// Antigravity（agy 命令行）专用的纯解析模块：
/// 状态机、退避、通知、界面呈现全部复用 `WakeCore.swift`；本文件只管
/// 1. 两组模型（Gemini；Claude · GPT）各自的唤醒目标定义；
/// 2. `agy usage --json` 读数 → 通用 `WakeQuotaReading`（含「窗口没开」的占位读数识别）；
/// 3. `agy -p … --output-format json` 唤醒结果解析。
public enum AntigravityWakeGroup: String, CaseIterable, Sendable {
    case gemini
    case thirdParty = "3p"

    public var targetID: WakeTargetID { WakeTargetID(tool: AntigravityWake.toolId, key: rawValue) }

    /// `agy usage` 里这一组 5h / 周窗口的 bucket id 前缀（与采集器 `_ANTIGRAVITY_QUOTA_WINDOWS` 一致）。
    public var bucketPrefix: String { rawValue }

    /// 唤醒用这一组里最便宜的模型（`agy models` 列出的 id；`agy usage` 说明了各组包含哪些模型）。
    public var wakeModel: String {
        switch self {
        case .gemini: return "gemini-4-hydrogen-low"
        case .thirdParty: return "claude-sonnet-5-5-low"
        }
    }

    public var label: String {
        switch self {
        case .gemini: return "Gemini 模型"
        case .thirdParty: return "Claude · GPT 模型"
        }
    }

    public static func from(_ id: WakeTargetID) -> AntigravityWakeGroup? {
        guard id.tool == AntigravityWake.toolId else { return nil }
        return AntigravityWakeGroup(rawValue: id.key)
    }

    /// `agy usage` 里组名（如「Gemini Models」「Claude and GPT models」）对应哪一组；bucket id 缺失时兜底用。
    fileprivate static func fromGroupName(_ name: String) -> AntigravityWakeGroup? {
        let lower = name.lowercased()
        if lower.contains("gemini") { return lower.contains("argon") ? nil : .gemini }
        if lower.contains("claude") || lower.contains("gpt") || lower.contains("third") { return .thirdParty }
        return nil
    }
}

public enum AntigravityWake {
    public static let toolId = "antigravity"

    /// 唤醒命令的工作目录名。agy 会把工作目录写进会话库，采集器按这个名字认出唤醒会话、不计入用量统计；
    /// 采集器 `usage.30s.py` 里的 `_ANTIGRAVITY_WAKE_DIR_NAME` 必须相同（`tests/test_antigravity_wake.py` 守着）。
    public static let workDirectoryName = "tokei-agy-wake"

    public static let prompt = "Reply with the single word: ok"

    public static let usageArguments = ["usage", "--json"]

    public static func wakeArguments(for group: AntigravityWakeGroup) -> [String] {
        [
            "-p", prompt,
            "--model", group.wakeModel,
            "--disable-slash-commands",
            "--sandbox",
            "--output-format", "json",
            "--print-timeout", "120s",
        ]
    }

    /// agy 的参数解析遇到第一个位置参数就停，`--yes` 必须写在会话号前面，否则会被当成会话号、什么都不删。
    public static func cleanArguments(conversationId: String) -> [String] {
        ["conversations", "clean", "--yes", conversationId]
    }

    /// 只认明确的「没登录 / 要重新登录」说法；「error signing request」「login.go」这类不能算。
    private static let loginPattern = try! NSRegularExpression(
        pattern: #"\b(?:not\s+logged\s+in|logged\s+out|not\s+signed\s+in|signed\s+out|please\s+(?:log|sign)\s*in|(?:log|sign)\s*in\s+again|unauthenticated|login\s+required|re-?authenticate)\b"#,
        options: [.caseInsensitive]
    )

    static func looksLoggedOut(_ text: String) -> Bool {
        if WakeAuthTextClassifier.isAuthFailure(text) { return true }
        let range = NSRange(text.startIndex..., in: text)
        return loginPattern.firstMatch(in: text, range: range) != nil
    }

    /// 输出里的 JSON 结果对象：agy 偶尔在前后夹一行 warning（标准错误合并进来），先逐行找，找不到再取首尾大括号之间。
    static func jsonObject(in text: String) -> [String: Any]? {
        func parse(_ fragment: Substring) -> [String: Any]? {
            guard let data = fragment.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("{"), let object = parse(Substring(trimmed)), object["status"] != nil {
                return object
            }
        }
        guard let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close else { return nil }
        return parse(text[open...close])
    }

    /// 读额度成功时，这个账号有哪几组模型（免费账号可能没有 Claude · GPT 那组）；读不出返回 nil。
    public static func availableGroups(status: Int32?, text: String) -> Set<AntigravityWakeGroup>? {
        guard status != nil, let object = jsonObject(in: text),
              (object["status"] as? String)?.uppercased() == "SUCCESS" else { return nil }
        return Set(AntigravityWakeGroup.allCases.filter { buckets(in: object, group: $0)?.session != nil })
    }

    static func epoch(_ value: Any?) -> Int? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: text) { return Int(date.timeIntervalSince1970) }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text).map { Int($0.timeIntervalSince1970) }
    }

    // MARK: - 额度

    public struct Bucket: Equatable, Sendable {
        public var remaining: Double?
        public var reset: Int?
    }

    /// `agy usage --json` → 某一组的 5h / 周 bucket；读不出返回 nil。
    static func buckets(in object: [String: Any], group: AntigravityWakeGroup) -> (session: Bucket?, week: Bucket?)? {
        guard let command = object["command"] as? [String: Any],
              let data = command["data"] as? [String: Any],
              let groups = data["groups"] as? [[String: Any]] else { return nil }
        var session: Bucket?
        var week: Bucket?
        for entry in groups {
            let entryGroup = AntigravityWakeGroup.fromGroupName(entry["name"] as? String ?? "")
            for bucket in entry["buckets"] as? [[String: Any]] ?? [] {
                let id = (bucket["id"] as? String ?? "").lowercased()
                let window = (bucket["window"] as? String ?? "").lowercased()
                let belongs = id.hasPrefix(group.bucketPrefix + "-") || (id.isEmpty && entryGroup == group)
                guard belongs else { continue }
                let value = Bucket(
                    remaining: (bucket["remaining_fraction"] as? NSNumber)?.doubleValue,
                    reset: epoch(bucket["reset_time"])
                )
                if id.hasSuffix("-5h") || window == "5h" {
                    session = session ?? value
                } else if id.hasSuffix("-weekly") || window == "weekly" {
                    week = week ?? value
                }
            }
        }
        return (session, week)
    }

    /// 窗口没开时 agy 报「剩 100%、约 5 小时后重置」的占位数，重置时间随读取时刻一直往后挪；
    /// 这种读数不能当成「窗口正在进行」（采集器 `_antigravity_is_full_window_placeholder` 是同一判断）。
    public static func isIdlePlaceholder(_ bucket: Bucket, now: Int) -> Bool {
        guard let remaining = bucket.remaining, remaining >= 1 - 1e-9, let reset = bucket.reset else { return false }
        return reset - now >= WakePolicy.windowLength - 300
    }

    /// 这一组 5h 窗口的原始重置时间（不管是不是占位数）。
    public static func rawSessionReset(text: String, group: AntigravityWakeGroup) -> Int? {
        guard let object = jsonObject(in: text) else { return nil }
        return buckets(in: object, group: group)?.session?.reset
    }

    /// 两次读数至少隔这么久：跨过一个整分钟，服务端按分钟取整或缓存几十秒时占位数也会变。
    public static let confirmReadGap = 65

    /// 刚唤醒完剩余比例可能还显示 100%，单看一次和占位数分不开；隔一分多钟读两次就能分：
    /// 占位数的重置时间贴着「读取时刻 + 5 小时」往后挪，真窗口的重置时间不动、而且早于第二次读数 + 5 小时。
    public static func startedBetweenReads(
        first: String, firstAt: Int, second: String, secondAt: Int, group: AntigravityWakeGroup
    ) -> Int? {
        guard secondAt - firstAt >= confirmReadGap,
              let a = rawSessionReset(text: first, group: group),
              let b = rawSessionReset(text: second, group: group),
              abs(a - b) <= 1, b > secondAt,
              b <= secondAt + WakePolicy.windowLength - 30 else { return nil }
        return b
    }

    public static func parseUsage(status: Int32?, text: String, group: AntigravityWakeGroup, now: Int) -> WakeQuotaReading {
        guard status != nil else { return WakeQuotaReading(unavailable: true) }
        let object = jsonObject(in: text)
        let ok = (object?["status"] as? String)?.uppercased() == "SUCCESS"
        guard ok, let object, let found = buckets(in: object, group: group), let session = found.session else {
            if looksLoggedOut(text) { return WakeQuotaReading(authExpired: true) }
            // 读成功了但账号里没有这组模型（如免费账号没有 Claude · GPT）：当「认不出」处理，绝不唤醒。
            if ok { return WakeQuotaReading() }
            return WakeQuotaReading(unavailable: true)
        }
        var reading = WakeQuotaReading(recognized: true)
        if let week = found.week, let remaining = week.remaining {
            reading.weekUsed = max(0, min(100, (1 - remaining) * 100))
            reading.weekReset = week.reset
        }
        if let remaining = session.remaining {
            reading.sessionUsed = max(0, min(100, (1 - remaining) * 100))
        }
        if let reset = session.reset, reset > now, !isIdlePlaceholder(session, now: now) {
            reading.sessionReset = reset
        } else {
            reading.sessionUsed = 0
        }
        return reading
    }

    public static func parseAuth(status: Int32?, text: String) -> WakeAuthProbeResult {
        guard status != nil else { return .transientError("agy usage 超时或未找到程序") }
        if (jsonObject(in: text)?["status"] as? String)?.uppercased() == "SUCCESS" {
            return .valid(email: nil, accountId: nil, expiresAt: nil)
        }
        if looksLoggedOut(text) {
            return .expired(reason: "Antigravity 命令行没有登录或登录已过期")
        }
        return .transientError(WakeAuthTextClassifier.sanitizeError(text.isEmpty ? "agy usage 无输出" : text))
    }

    // MARK: - 唤醒

    private static let uuidPattern = try! NSRegularExpression(
        pattern: "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", options: [.caseInsensitive]
    )

    /// 只认标准 UUID：会话号要原样交给 `agy conversations clean`，不能像参数（如 `--all`）。
    public static func conversationId(in text: String) -> String? {
        guard let id = jsonObject(in: text)?["conversation_id"] as? String,
              uuidPattern.firstMatch(in: id, range: NSRange(id.startIndex..., in: id)) != nil else { return nil }
        return id
    }

    /// `agy -p … --output-format json`：状态 SUCCESS 且有回话算发出去了；窗口有没有点着由之后的额度读数确认。
    public static func parseWake(status: Int32?, text: String, weekReset: Int? = nil) -> WakeExecutionOutcome {
        let object = jsonObject(in: text)
        let state = (object?["status"] as? String)?.uppercased()
        let reply = (object?["response"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if status == 0, state == "SUCCESS", !reply.isEmpty {
            return .ok(reading: nil, estimatedReset: nil, confirmMethod: "agy-reply")
        }
        let detail = [object?["error"] as? String, object?["response"] as? String, text]
            .compactMap { $0 }.joined(separator: " ")
        if looksLoggedOut(detail) {
            return .authExpired(reason: "Antigravity 命令行没有登录或登录已过期")
        }
        let lower = detail.lowercased()
        if lower.contains("resource_exhausted") || lower.contains("quota") || lower.contains("limit reached")
            || lower.contains("usage limit") {
            return .weekLimit(resetAt: weekReset)
        }
        guard status != nil else { return .failed(reason: "agy 超过 2 分半钟没有回应（多半是网络卡住，会自动重试）") }
        let hint = text.split(whereSeparator: \.isNewline).last.map(String.init) ?? "exit \(status!)"
        return .failed(reason: WakeAuthTextClassifier.sanitizeError(hint))
    }
}
