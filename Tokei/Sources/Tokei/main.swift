import AppKit
import Foundation
import GrokBotBridge

// 程序入口。同一个可执行文件身兼几职，按命令行参数自上而下依次判断，顺序有讲究：
// 1. 被 App 自己当帮手子进程拉起（Grok Bot、凭据、登录项）：做完就退出，不进界面；
// 2. 开发、截图用的开关：先把各种「初始状态」摆好，再出图（出图的分支自己退出）；
// 3. 都不是，就作为菜单栏 App 正常启动。

private let launchArguments = CommandLine.arguments

/// 开关 `flag` 后面紧跟的那个参数；没有这个开关，或它已是最后一个参数时为 nil。
private func launchArgument(after flag: String) -> String? {
    guard let at = launchArguments.firstIndex(of: flag), launchArguments.indices.contains(at + 1) else { return nil }
    return launchArguments[at + 1]
}

/// 输出类开关：给了开关就返回它后面的路径，没写路径用 `fallback`；没给开关返回 nil。
private func launchOutput(_ flag: String, default fallback: String) -> String? {
    guard launchArguments.contains(flag) else { return nil }
    return launchArgument(after: flag) ?? fallback
}

/// `a,b,c` 拆成集合。
private func launchList(after flag: String) -> Set<String>? {
    launchArgument(after: flag).map { Set($0.split(separator: ",").map(String.init)) }
}

// MARK: - 1. 帮手子进程

private let helperEntries: [() -> Bool] = [
    { GrokBotHelperManager.runIfRequested() },
    { GrokBotQuotaBridge.runIfRequested() },
    { ProviderCredentialStore.runIfRequested() },
    { LoginItemCommandLine.runIfRequested() },
]
// 逐个问「是不是叫我」，第一个认领的做完就结束，后面的不再问。
if helperEntries.contains(where: { $0() }) { exit(0) }

// MARK: - 2. 开发与截图

if let path = launchOutput("--make-icon", default: "/tmp/tokei_icon.png") {
    AppIconRenderer.run(path: path)
}
if let folder = launchOutput("--make-iconset", default: "/tmp/AppIcon.iconset") {
    AppIconRenderer.runIconset(dir: folder)
}

// 离屏截图检查各语言排版：Tokei --lang en --shot /tmp/en.png
if let language = launchArgument(after: "--lang") {
    L10n.forcedLanguage = AppLanguage(rawValue: language)
}

if launchArguments.contains("--no-backdrop") { RenderMode.transparentBackdrop = true }

private let isShotRun = launchArguments.contains { ($0.hasPrefix("--") && $0.hasSuffix("shot")) || $0.hasSuffix("-sample") }
if let skin = launchArgument(after: "--skin") {
    // 指定皮肤出图：Tokei --skin wed --shot /tmp/wed.png（rotate / glass / mon…sun），不改用户设置。
    // 悬停卡片样本这类不建 Store 的截图也要用上这套皮肤，所以当场解析。
    SkinChoice.overrideForShot = skin
    SkinRuntime.current = SkinChoice.resolve(SkinChoice.stored, date: Date())
} else if isShotRun, Bundle.main.bundleIdentifier != "com.tokei.app",
          let installed = UserDefaults(suiteName: "com.tokei.app")?.string(forKey: SkinChoice.defaultsKey) {
    // 没指定皮肤的截图：照装好的 Tokei 当前用的皮肤画（只读）。swift build 出来的裸程序不在 .app 包里，
    // 默认读的是另一份空设置（~/Library/Preferences/Tokei.plist），会按「每日轮换」画成别的皮肤。
    SkinChoice.overrideForShot = installed
    SkinRuntime.current = SkinChoice.resolve(installed, date: Date())
}

if let mode = launchArgument(after: "--mode") {
    let pages: [String: PanelView.PanelMode] = [
        "cards": .cards, "quota": .quotaHistory, "dashboard": .dashboard, "news": .news,
        "accounts": .accounts, "projects": .projects, "tools": .tools, "settings": .settings,
    ]
    PanelView.initialMode = pages[mode] ?? .cards
}
if let tools = launchList(after: "--expand") {
    PanelView.initialExpandedTools = tools
}

// 额度明细的只读样例文件只给总览 / 额度页的离屏截图用，进不了正常启动。
let offlineShot = RenderMode.isOfflineShot
QuotaDetailRepository.fixtureMode = offlineShot  // 只有离屏截图才读样例
if launchArguments.contains("--quota-detail-json") {
    let pageAllowsFixture = PanelView.initialMode == .cards || PanelView.initialMode == .quotaHistory
    guard offlineShot, launchArguments.contains("--shot"), pageAllowsFixture,
          let file = launchArgument(after: "--quota-detail-json"), !file.hasPrefix("--") else {
        fputs("Tokei --quota-detail-json needs --usage <file> and --shot <file>, in cards or quota mode\n", stderr)
        exit(EX_USAGE)
    }
    let fixture = URL(fileURLWithPath: file)
    // 先试着解析一遍：文件有问题就在这里直接报错退出，别拖到出图时才暴露。
    let probe = Result { try JSONDecoder().decode(QuotaDetailPayload.self, from: Data(contentsOf: fixture)) }
    if case .failure(let reason) = probe {
        fputs("Tokei --quota-detail-json: \(reason)\n", stderr)
        exit(EX_DATAERR)
    }
    QuotaDetailRepository.fixtureURL = fixture
}

if launchArguments.contains("--expand-models") { PanelView.expandModelsForShot = true }

// 设置子页：--settings-page appearance|menubar|aiTools|privacy|sync|data，不写就是目录。
// 旧写法 --tab general|reminders|tools、backup、maintenance 也认，映射见 SettingsPage.named。
private let settingsFlag = launchArguments.contains("--settings-page") ? "--settings-page" : "--tab"
if let page = launchArgument(after: settingsFlag) {
    PanelView.initialSettingsPage = SettingsPage.named(page)
}
if let open = launchList(after: "--settings-open") {
    PanelView.initialSettingsOpen = open
}

if let path = launchOutput("--share-shot", default: "/tmp/tokei_share.png") { ShareShot.run(path: path) }
if let path = launchOutput("--shot", default: "/tmp/tokei_shot.png") { Shot.run(path: path) }
if let path = launchOutput("--page-shot", default: "/tmp/tokei_page.png") { Shot.pageShot(path: path) }

// 量滚动时每帧主线程耗时和掉帧（见 ScrollPerfHarness.swift），不启动完整 App。
if launchArguments.contains("--scroll-perf") { ScrollPerf.run() }

// MARK: - 3. 菜单栏 App

let app = NSApplication.shared
let delegate: AppDelegate = AppDelegate()
app.delegate = delegate
_ = app.setActivationPolicy(.accessory)
NSApp.run()
