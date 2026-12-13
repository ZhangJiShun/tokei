import AppKit
import Foundation
import GrokBotBridge

if GrokBotHelperManager.runIfRequested() {
    exit(0)
}

if GrokBotQuotaBridge.runIfRequested() {
    exit(0)
}

if ProviderCredentialStore.runIfRequested() {
    exit(0)
}

if LoginItemCommandLine.runIfRequested() {
    exit(0)
}

if let idx = CommandLine.arguments.firstIndex(of: "--make-icon") {
    let out = CommandLine.arguments.count > idx + 1
        ? CommandLine.arguments[idx + 1] : "/tmp/tokei_icon.png"
    AppIconRenderer.run(path: out)
}

if let idx = CommandLine.arguments.firstIndex(of: "--make-iconset") {
    let out = CommandLine.arguments.count > idx + 1
        ? CommandLine.arguments[idx + 1] : "/tmp/AppIcon.iconset"
    AppIconRenderer.runIconset(dir: out)
}

if let idx = CommandLine.arguments.firstIndex(of: "--lang"),
   CommandLine.arguments.count > idx + 1 {
    // 离屏截图检查各语言排版用：Tokei --lang en --shot /tmp/en.png
    L10n.forcedLanguage = AppLanguage(rawValue: CommandLine.arguments[idx + 1])
}

if CommandLine.arguments.contains("--no-backdrop") { RenderMode.transparentBackdrop = true }
if let idx = CommandLine.arguments.firstIndex(of: "--skin"),
   CommandLine.arguments.count > idx + 1 {
    // 离屏截图检查各皮肤用：Tokei --skin wed --shot /tmp/wed.png（rotate / glass / mon…sun），不改用户设置。
    SkinChoice.overrideForShot = CommandLine.arguments[idx + 1]
    // 悬停卡片样本这类不建 Store 的截图也要用上这套皮肤。
    SkinRuntime.current = SkinChoice.resolve(SkinChoice.stored, date: Date())
} else if CommandLine.arguments.contains(where: { $0.hasPrefix("--") && $0.hasSuffix("shot") || $0.hasSuffix("-sample") }),
          Bundle.main.bundleIdentifier != "com.tokei.app",
          let installed = UserDefaults(suiteName: "com.tokei.app")?.string(forKey: SkinChoice.defaultsKey) {
    // 没指定 --skin 的离屏截图：照装好的 Tokei 当前用的皮肤画（只读，不改设置）。
    // swift build 出来的裸程序不在 .app 包里、没有 com.tokei.app 这个身份，
    // 默认读的是另一份空设置（~/Library/Preferences/Tokei.plist），会按「每日轮换」画成别的皮肤。
    SkinChoice.overrideForShot = installed
    SkinRuntime.current = SkinChoice.resolve(installed, date: Date())
}

if let idx = CommandLine.arguments.firstIndex(of: "--mode"),
   CommandLine.arguments.count > idx + 1 {
    let modes: [String: PanelView.PanelMode] = [
        "cards": .cards, "settings": .settings, "dashboard": .dashboard,
        "quota": .quotaHistory, "news": .news, "tools": .tools, "accounts": .accounts, "projects": .projects,
    ]
    PanelView.initialMode = modes[CommandLine.arguments[idx + 1]] ?? .cards
}

if let idx = CommandLine.arguments.firstIndex(of: "--expand"), CommandLine.arguments.count > idx + 1 {
    PanelView.initialExpandedTools = Set(CommandLine.arguments[idx + 1].split(separator: ",").map(String.init))
}
// 只读 fixture 只能用于卡片/额度离屏截图，不进入常规应用启动路径。
let offlineShot = RenderMode.isOfflineShot
QuotaDetailRepository.fixtureMode = offlineShot
if let idx = CommandLine.arguments.firstIndex(of: "--quota-detail-json") {
    guard offlineShot, CommandLine.arguments.contains("--shot"),
          CommandLine.arguments.count > idx + 1,
          !CommandLine.arguments[idx + 1].hasPrefix("--"),
          PanelView.initialMode == .cards || PanelView.initialMode == .quotaHistory else {
        fputs("Tokei --quota-detail-json requires --usage <file> --shot <file> and cards/quota mode\n", stderr)
        exit(64)
    }
    let url = URL(fileURLWithPath: CommandLine.arguments[idx + 1])
    do {
        _ = try JSONDecoder().decode(QuotaDetailPayload.self, from: Data(contentsOf: url))
        QuotaDetailRepository.fixtureURL = url
    } catch {
        fputs("Tokei --quota-detail-json: \(error)\n", stderr)
        exit(65)
    }
}

if CommandLine.arguments.contains("--expand-models") {
    PanelView.expandModelsForShot = true
}
// 设置子页：--settings-page appearance|menubar|aiTools|privacy|sync|data；不写 = 目录。
// 旧名字（--tab general|reminders|tools、backup、maintenance）映射到现在装着它内容的子页，见 SettingsPage.named。
if let idx = CommandLine.arguments.firstIndex(of: "--settings-page") ?? CommandLine.arguments.firstIndex(of: "--tab"),
   CommandLine.arguments.count > idx + 1 {
    PanelView.initialSettingsPage = SettingsPage.named(CommandLine.arguments[idx + 1])
}
if let idx = CommandLine.arguments.firstIndex(of: "--settings-open"), CommandLine.arguments.count > idx + 1 {
    PanelView.initialSettingsOpen = Set(CommandLine.arguments[idx + 1].split(separator: ",").map(String.init))
}

if let idx = CommandLine.arguments.firstIndex(of: "--share-shot") {
    let out = CommandLine.arguments.count > idx + 1
        ? CommandLine.arguments[idx + 1] : "/tmp/tokei_share.png"
    ShareShot.run(path: out)
}

if let idx = CommandLine.arguments.firstIndex(of: "--shot") {
    let out = CommandLine.arguments.count > idx + 1
        ? CommandLine.arguments[idx + 1] : "/tmp/tokei_shot.png"
    Shot.run(path: out)
}

if let idx = CommandLine.arguments.firstIndex(of: "--page-shot") {
    let out = CommandLine.arguments.count > idx + 1
        ? CommandLine.arguments[idx + 1] : "/tmp/tokei_page.png"
    Shot.pageShot(path: out)
}

// 开发用：量滚动时每帧主线程耗时和掉帧（见 ScrollPerfHarness.swift），不启动完整 App。
if CommandLine.arguments.contains("--scroll-perf") { ScrollPerf.run() }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
