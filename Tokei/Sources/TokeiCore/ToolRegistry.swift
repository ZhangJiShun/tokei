import Foundation

/// Single Source of Truth for AI tool metadata: canonical IDs, aliases, display names,
/// brand RGB colors, and visibility defaults. Zero UI framework dependency so both pure
/// logic and SwiftUI/AppKit layers read the exact same table.
public struct ToolRGB: Equatable, Hashable {
    public let r: Double
    public let g: Double
    public let b: Double

    public init(r: Double, g: Double, b: Double) {
        self.r = r
        self.g = g
        self.b = b
    }
}

public struct ToolSpec: Equatable, Identifiable {
    /// Canonical tool identifier (matches `PanelView` card IDs).
    public let id: String
    /// Accepted alias keys (e.g. collector snake_case vs UI kebab-case, display names).
    public let aliases: [String]
    /// Human-readable display name.
    public let displayName: String
    /// UserDefaults key controlling visibility in Overview (`show*`).
    public let showKey: String
    /// Default visibility when no preference is stored.
    public let defaultVisible: Bool
    /// Canonical sRGB brand color (dark-mode base; light mode blends 10% black in Theme).
    public let rgb: ToolRGB

    public init(
        id: String,
        aliases: [String],
        displayName: String,
        showKey: String,
        defaultVisible: Bool,
        rgb: ToolRGB
    ) {
        self.id = id
        self.aliases = aliases
        self.displayName = displayName
        self.showKey = showKey
        self.defaultVisible = defaultVisible
        self.rgb = rgb
    }
}

public enum ToolRegistry {
    public static let all: [ToolSpec] = [
        .init(id: "claude", aliases: ["Claude Code"], displayName: "Claude Code",
              showKey: "showClaude", defaultVisible: true, rgb: .init(r: 0.92, g: 0.52, b: 0.40)),
        .init(id: "codex", aliases: ["Codex", "codex_reserve", "Luna Reserve"], displayName: "Codex",
              showKey: "showCodex", defaultVisible: true, rgb: .init(r: 0.42, g: 0.68, b: 0.98)),
        .init(id: "gemini", aliases: ["antigravity", "Gemini", "Gemini / Antigravity"], displayName: "Gemini",
              showKey: "showGemini", defaultVisible: true, rgb: .init(r: 0.62, g: 0.52, b: 0.92)),
        .init(id: "cursor", aliases: ["Cursor"], displayName: "Cursor",
              showKey: "showCursor", defaultVisible: false, rgb: .init(r: 0.72, g: 0.77, b: 0.90)),
        .init(id: "zed", aliases: ["Zed"], displayName: "Zed",
              showKey: "showZed", defaultVisible: false, rgb: .init(r: 0.93, g: 0.38, b: 0.30)),
        .init(id: "sub2api", aliases: ["Sub2API"], displayName: "Sub2API",
              showKey: "showSub2API", defaultVisible: false, rgb: .init(r: 0.18, g: 0.78, b: 0.85)),
        .init(id: "zai", aliases: ["z.ai", "z.ai / GLM"], displayName: "z.ai / GLM",
              showKey: "showZai", defaultVisible: false, rgb: .init(r: 0.38, g: 0.67, b: 0.98)),
        .init(id: "grok", aliases: ["Grok"], displayName: "Grok",
              showKey: "showGrok", defaultVisible: true, rgb: .init(r: 0.65, g: 0.68, b: 0.75)),
        .init(id: "grok-bot", aliases: ["grok_bot", "Grok Bot"], displayName: "Grok Bot",
              showKey: "showGrokBot", defaultVisible: true, rgb: .init(r: 0.95, g: 0.40, b: 0.64)),
        .init(id: "doubaowork", aliases: ["Doubao Work"], displayName: "Doubao Work",
              showKey: "showDoubaoWork", defaultVisible: true, rgb: .init(r: 0.65, g: 0.82, b: 0.29)),
        .init(id: "qoder", aliases: ["Qoder Desktop"], displayName: "Qoder Desktop",
              showKey: "showQoderIde", defaultVisible: true, rgb: .init(r: 0.90, g: 0.75, b: 0.35)),
        .init(id: "qoderwork", aliases: ["QoderWork"], displayName: "QoderWork",
              showKey: "showQoderWork", defaultVisible: true, rgb: .init(r: 0.75, g: 0.65, b: 0.30)),
        .init(id: "qodercli", aliases: ["Qoder CLI"], displayName: "Qoder CLI",
              showKey: "showQoderCli", defaultVisible: true, rgb: .init(r: 0.96, g: 0.84, b: 0.45)),
        .init(id: "qodercli_cn", aliases: ["Qoder CN"], displayName: "Qoder CN",
              showKey: "showQoderCliCN", defaultVisible: true, rgb: .init(r: 0.98, g: 0.62, b: 0.35)),
        .init(id: "hermes", aliases: ["Hermes"], displayName: "Hermes",
              showKey: "showHermes", defaultVisible: true, rgb: .init(r: 0.40, g: 0.82, b: 0.60)),
        .init(id: "zcode", aliases: ["ZCode"], displayName: "ZCode",
              showKey: "showZcode", defaultVisible: true, rgb: .init(r: 0.52, g: 0.80, b: 0.34)),
        .init(id: "mimocode", aliases: ["MiMoCode"], displayName: "MiMoCode",
              showKey: "showMimoCode", defaultVisible: true, rgb: .init(r: 0.95, g: 0.50, b: 0.26)),
        .init(id: "openclaw", aliases: ["OpenClaw"], displayName: "OpenClaw",
              showKey: "showOpenClaw", defaultVisible: true, rgb: .init(r: 0.85, g: 0.45, b: 0.68)),
        .init(id: "pi", aliases: ["Pi"], displayName: "Pi",
              showKey: "showPi", defaultVisible: true, rgb: .init(r: 0.74, g: 0.58, b: 0.95)),
        .init(id: "prime_agent", aliases: ["Prime Agent"], displayName: "Prime Agent",
              showKey: "showPrimeAgent", defaultVisible: true, rgb: .init(r: 0.96, g: 0.58, b: 0.28)),
        .init(id: "workbuddy", aliases: ["WorkBuddy"], displayName: "WorkBuddy",
              showKey: "showWorkBuddy", defaultVisible: true, rgb: .init(r: 0.25, g: 0.78, b: 0.72)),
        .init(id: "workbuddy-ai", aliases: ["workbuddy_ai", "WorkBuddy Intl."], displayName: "WorkBuddy Intl.",
              showKey: "showWorkBuddyAI", defaultVisible: true, rgb: .init(r: 0.36, g: 0.66, b: 0.94)),
        .init(id: "codebuddy", aliases: ["CodeBuddy"], displayName: "CodeBuddy",
              showKey: "showCodeBuddy", defaultVisible: true, rgb: .init(r: 0.46, g: 0.58, b: 0.96)),
        .init(id: "deepseek_harness", aliases: ["DeepSeek Harness"], displayName: "DeepSeek Harness",
              showKey: "showDeepSeekHarness", defaultVisible: true, rgb: .init(r: 0.18, g: 0.58, b: 0.94)),
        .init(id: "opencode", aliases: ["OpenCode"], displayName: "OpenCode",
              showKey: "showOpenCode", defaultVisible: true, rgb: .init(r: 0.55, g: 0.75, b: 0.90)),
        .init(id: "qwencode", aliases: ["Qwen Code"], displayName: "Qwen Code",
              showKey: "showQwenCode", defaultVisible: true, rgb: .init(r: 0.48, g: 0.55, b: 0.95)),
        .init(id: "qwenwork", aliases: ["千问办公"], displayName: "千问办公", // l10n-ignore
              showKey: "showQwenWork", defaultVisible: true, rgb: .init(r: 0.24, g: 0.72, b: 0.68)),
        .init(id: "kimicode", aliases: ["Kimi Code"], displayName: "Kimi Code",
              showKey: "showKimiCode", defaultVisible: true, rgb: .init(r: 0.20, g: 0.78, b: 0.66)),
        .init(id: "musecode", aliases: ["Muse Code"], displayName: "Muse Code",
              showKey: "showMuseCode", defaultVisible: true, rgb: .init(r: 0.10, g: 0.42, b: 0.92)),
        .init(id: "cmdcode", aliases: ["Command Code"], displayName: "Command Code",
              showKey: "showCmdCode", defaultVisible: true, rgb: .init(r: 0.22, g: 0.68, b: 0.32)),
        .init(id: "copilot", aliases: ["GitHub Copilot"], displayName: "GitHub Copilot",
              showKey: "showCopilot", defaultVisible: true, rgb: .init(r: 0.54, g: 0.34, b: 0.90)),
        .init(id: "devin", aliases: ["Devin"], displayName: "Devin",
              showKey: "showDevin", defaultVisible: true, rgb: .init(r: 0.42, g: 0.47, b: 0.98)),
        .init(id: "minimax", aliases: ["MiniMax Code"], displayName: "MiniMax Code",
              showKey: "showMiniMax", defaultVisible: true, rgb: .init(r: 0.91, g: 0.25, b: 0.40)),
    ]

    private static let byKey: [String: ToolSpec] = {
        var map: [String: ToolSpec] = [:]
        for spec in all {
            map[spec.id] = spec
            for alias in spec.aliases {
                map[alias] = spec
            }
        }
        return map
    }()

    /// Resolve any tool ID, collector key (`workbuddy_ai`, `grok_bot`), or display name (`"Claude Code"`).
    public static func lookup(_ key: String) -> ToolSpec? {
        byKey[key]
    }

    public static func canonicalID(_ key: String) -> String {
        byKey[key]?.id ?? key
    }

    public static func rgb(for key: String) -> ToolRGB? {
        byKey[key]?.rgb
    }
}
