import SwiftUI
import AppKit
import TokeiUpdateSecurity

/// 项目页的一行：采集器 `--projects` 输出里的一个项目。
struct TrailEntry: Codable {
    let path: String
    let name: String
    /// 最近活跃日期，`yyyy-MM-dd`。
    let lastActive: String
    let sessions: Int
    let tokens: Int
    let cost: Double
    /// 人民币计价的花费（只有按人民币计价的工具才有）。
    let costCNY: Double?
    /// 用得最多的模型名，可能为空串。
    let topModel: String
    /// 用过的工具 id，用来画色点。
    let tools: [String]
    /// 正在监听的本地端口；没有则为空。
    let ports: [Int]?

    private enum CodingKeys: String, CodingKey {
        case path, name, sessions, tokens, cost, tools, ports
        case lastActive = "last_active", costCNY = "cost_cny", topModel = "top_model"
    }
}

/// 项目页上的搜索词、排序和「显示临时目录」开关；换页再回来还在。
final class ProjectTrailSelectionState: ObservableObject {
    @Published var query = ""
    @Published var showTemporary = false
    @Published var sortByUsage = false
}

/// 在各种终端 / 编辑器里打开项目目录。
private enum ProjectLauncher {
    /// 用 `open -a <应用> <路径>` 打开；失败（没装、路径不存在）写到 stderr，不静默吞掉。
    static func openWithApp(_ app: String, _ path: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-a", app, path]
        let errors = Pipe()
        task.standardError = errors
        task.standardOutput = FileHandle.nullDevice
        task.terminationHandler = { finished in
            guard finished.terminationStatus != 0 else { return }
            let text = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            fputs("Tokei open -a \(app) failed: status=\(finished.terminationStatus) \(text)\n", stderr)
        }
        do { try task.run() } catch {
            fputs("Tokei open -a \(app) failed to launch: \(error.localizedDescription)\n", stderr)
        }
    }

    /// 脚本里的参数单独传，不拼进脚本文本，路径里有引号也安全。
    private static func runScript(_ script: String, argument: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", script, argument]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
    }

    static func terminal(_ path: String) {
        runScript(
            """
            on run argv
                tell application "Terminal"
                    do script (item 1 of argv)
                    activate
                end tell
            end run
            """,
            argument: "cd -- \(ShellEscaping.singleQuoted(path))")
    }

    static func iTerm(_ path: String) {
        let inner = "cd -- \(ShellEscaping.singleQuoted(path)) && exec /bin/zsh"
        runScript(
            """
            on run argv
                tell application "iTerm"
                    create window with default profile command (item 1 of argv)
                    activate
                end tell
            end run
            """,
            argument: "/bin/zsh -c \(ShellEscaping.singleQuoted(inner))")
    }

    /// GUI App 的 PATH 里没有 homebrew，`env ghostty` 找不到，所以也走 open -a。
    static func ghostty(_ path: String) { openWithApp("Ghostty", path) }

    static func vscode(_ path: String) { openWithApp("Visual Studio Code", path) }

    static func reveal(_ path: String) {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }

    static func copy(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }
}

struct ProjectTrailPage: View {
    /// 读项目列表在后台并发队列上跑（扫日志可能要好几秒），结果回主线程再落到界面。
    private static let scanQueue = DispatchQueue(label: "tokei.projects-scan", qos: .utility, attributes: .concurrent)
    private final class LoadCoordinator {
        var isMounted = false
        var isVisible = false
        var hasCached = false
        var loadFailed = false
        var generation = 0
        var retryWork: DispatchWorkItem?
    }

    @ObservedObject var trimModel: PanelTrimModel
    @ObservedObject private var selection: ProjectTrailSelectionState
    @Binding var cached: [TrailEntry]?
    @State private var loading: Bool = false
    @State private var inFlight = false
    @State private var loadFailed = false
    @State private var autoRetries = 0
    @State private var coordinator = LoadCoordinator()
    @Environment(\.tokeiPanelVisible) private var panelVisible
    @Environment(\.tokeiPageActive) private var pageActive
    @AppStorage("pinnedProjects") private var pinnedRaw: String = ""
    /// 隐藏项目名（和用量页「项目排行」同一个开关）。
    @AppStorage("hideProjects") private var hideProjects = false

    init(cached: Binding<[TrailEntry]?>,
         trimModel: PanelTrimModel = PanelTrimModel(),
         selection: ProjectTrailSelectionState = ProjectTrailSelectionState()) {
        self._cached = cached
        self._trimModel = ObservedObject(wrappedValue: trimModel)
        self._selection = ObservedObject(wrappedValue: selection)
    }

    private var query: String {
        get { selection.query }
        nonmutating set { selection.query = newValue }
    }

    private var showTemporary: Bool {
        get { selection.showTemporary }
        nonmutating set { selection.showTemporary = newValue }
    }

    /// false = 最近活跃（分组），true = 用量最多（按 token 从多到少，不分组）。
    private var sortByUsage: Bool {
        get { selection.sortByUsage }
        nonmutating set { selection.sortByUsage = newValue }
    }

    private var projects: [TrailEntry] {
        guard let known = cached else { return [] }
        return known
    }

    private var pinnedPaths: Set<String> {
        let lines = pinnedRaw.split(separator: "\n")
        return Set(lines.map { String($0) })
    }

    private func flipPin(_ path: String) {
        var marked = pinnedPaths
        if marked.contains(path) { marked.remove(path) } else { marked.insert(path) }
        pinnedRaw = marked.sorted().joined(separator: "\n")
    }

    private static let tempFolderPrefixes = ["/private/tmp/", "/tmp/", "/private/var/folders/", "/var/folders/"]

    /// 路径落在系统临时目录下（测试、脚本临时跑出来的），项目页默认不列。
    static func isTemporary(_ path: String) -> Bool {
        tempFolderPrefixes.contains { path.hasPrefix($0) }
    }

    /// 要列出的项目，已排好序。
    /// 有搜索词时按名字或路径匹配（临时目录也能搜到）；否则隐藏没置顶的临时目录项目。
    /// 排序：置顶在前；选了「用量最多」时再按 token 多少；最后按最近活跃。
    private func visibleProjects(pinned: Set<String>) -> [TrailEntry] {
        let needle = query.lowercased()
        let candidates: [TrailEntry]
        if needle.isEmpty {
            candidates = projects.filter { showTemporary || pinned.contains($0.path) || !Self.isTemporary($0.path) }
        } else {
            candidates = projects.filter { $0.name.lowercased().contains(needle) || $0.path.lowercased().contains(needle) }
        }
        let usageFirst = sortByUsage
        return candidates.sorted { a, b in
            let aPinned = pinned.contains(a.path), bPinned = pinned.contains(b.path)
            if aPinned != bPinned { return aPinned }
            if usageFirst, a.tokens != b.tokens { return a.tokens > b.tokens }
            return a.lastActive > b.lastActive
        }
    }

    /// 列表分组，按「最近活跃」排序时才显示分组标题。
    private enum Bucket: CaseIterable {
        case pinned, today, thisWeek, earlier, dormant

        var title: String {
            switch self {
            case .pinned: L("置顶")
            case .today: L("今天")
            case .thisWeek: L("本周")
            case .earlier: L("更早")
            case .dormant: L("沉睡")
            }
        }

        /// 置顶优先；其余按最近活跃距今的天数：当天、7 天内、14 天内，再久或日期读不出来都算沉睡。
        static func of(_ project: TrailEntry, pinned: Bool, calendar: Calendar, today: Date) -> Bucket {
            if pinned { return .pinned }
            guard let active = ProjectTrailPage.parseDate(project.lastActive) else { return .dormant }
            let ageInDays = calendar.dateComponents([.day], from: calendar.startOfDay(for: active), to: today).day ?? 999
            switch ageInDays {
            case 0: return .today
            case ...7: return .thisWeek
            case 8...14: return .earlier
            default: return .dormant
            }
        }
    }

    var body: some View {
        // 切页会重建此视图；按需构建和布局项目行，减少首屏工作。
        LazyVStack(alignment: .leading, spacing: 10) {
            titleBar
            searchRow
            HStack(spacing: 8) {
                ChoiceSegmented(options: [(id: false, label: L("最近")), (id: true, label: L("用量最多"))],
                                selection: $selection.sortByUsage)
                    .frame(width: 170)
                Spacer()
            }
            if hideProjects {
                Text(L("已隐藏 %@ 个项目", projects.count)).ink(10, Theme.tTertiary)
            } else if cached == nil && loadFailed && !loading {
                // 读取失败且没有旧数据：不要一直转骨架屏，也不要说「没有项目」。
                centeredNote(L("加载失败"))
            } else if loading || cached == nil {
                VStack(spacing: 8) {
                    SkeletonBlock(height: 84); SkeletonBlock(height: 84); SkeletonBlock(height: 84); SkeletonBlock(height: 84)
                }
                .transition(.opacity)
            } else {
                // 同次构建只拆一次置顶列表、排一次序；分组共享当天边界。
                let pins = pinnedPaths
                let list = visibleProjects(pinned: pins)
                if list.isEmpty {
                    centeredNote(L("无匹配项目"))
                } else {
                    let calendar = Calendar.current
                    let today = calendar.startOfDay(for: Date())
                    // 按用量排序时不分组，整个列表当作一组。
                    let buckets: [Bucket: [TrailEntry]] = sortByUsage
                        ? [.pinned: list]
                        : Dictionary(grouping: list) {
                            Bucket.of($0, pinned: pins.contains($0.path), calendar: calendar, today: today)
                        }
                    // 行依次浮现：次序按显示顺序数，前 6 行错开，后面的和第 6 行同时。
                    let sameNamed = duplicateNames
                    let position = Dictionary(Bucket.allCases.flatMap { buckets[$0] ?? [] }.enumerated().map { ($1.path, $0) },
                                              uniquingKeysWith: { first, _ in first })
                    ForEach(Bucket.allCases, id: \.self) { bucket in
                        if let items = buckets[bucket], !items.isEmpty {
                            if !sortByUsage {
                                sectionTitle(bucket.title, dormant: bucket == .dormant)
                                    .staggerIn(position[items[0].path] ?? 0)
                            }
                            ForEach(items, id: \.path) { item in
                                projectRow(item, isPinned: pins.contains(item.path), dupNames: sameNamed)
                                    .staggerIn(position[item.path] ?? 0)
                            }
                        }
                    }
                    listFooter.staggerIn(Motion.staggerLimit)
                }
                temporaryToggle(pinned: pins)
            }
        }
        .animation(Motion.page, value: loading)
        .onAppear {
            coordinator.isMounted = true
            let visible = panelVisible && pageActive
            coordinator.isVisible = visible
            coordinator.hasCached = cached != nil
            coordinator.loadFailed = loadFailed
            if visible && (cached == nil || loadFailed) {
                loadData(silent: cached != nil, manual: true)
            }
        }
        .onDisappear {
            coordinator.isMounted = false
            coordinator.isVisible = false
            coordinator.generation &+= 1
            inFlight = false
            loading = false
            cancelRetry()
        }
        .onChange(of: trimModel.token) { _ in
            coordinator.generation &+= 1
            inFlight = false
            loading = false
            loadFailed = false
            coordinator.loadFailed = false
            cancelRetry()
        }
        .onChange(of: panelVisible && pageActive) { visible in
            handleVisibilityChange(visible)
        }
        .onChange(of: cached == nil) { isEmpty in
            coordinator.hasCached = !isEmpty
        }
    }

    /// 页标题一行：标题 + 「隐藏项目名」「刷新」两个圆形小按钮。
    private var titleBar: some View {
        HStack(spacing: 7) {
            Text(L("项目")).ink(15, Theme.tPrimary, weight: .bold)
            Spacer()
            roundButton(hideProjects ? "eye.slash.fill" : "eye",
                        tip: hideProjects ? L("显示项目名") : L("隐藏项目名")) {
                withAnimation(Motion.expand) { hideProjects.toggle() }
            }
            roundButton("arrow.clockwise", tip: L("刷新")) { loadData() }
        }
    }

    private func roundButton(_ symbol: String, tip text: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .ink(10, Theme.tTertiary, weight: .medium)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.primary.opacity(0.06)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .tip(text)
    }

    /// 列表位置上居中的一句灰字（加载失败、没有匹配项）。
    private func centeredNote(_ text: String) -> some View {
        HStack { Spacer(); Text(text).ink(11, Theme.tTertiary); Spacer() }
            .frame(height: 80)
    }

    private var searchField: some View {
        TextField(L("搜索项目…"), text: $selection.query)
            .font(.system(size: Theme.fontSize(11)))
            .textFieldStyle(.plain)
            .foregroundStyle(Theme.tPrimary)
    }

    private var clearQueryButton: some View {
        Button { query = "" } label: {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: Theme.fontSize(10)))
                .foregroundStyle(Theme.tTertiary)
        }
        .buttonStyle(.plain)
    }

    var searchRow: some View {
        let fieldShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").ink(10, Theme.tTertiary, weight: .medium)
            searchField
            if !query.isEmpty { clearQueryButton }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .background(fieldShape.fill(Color.primary.opacity(0.06)))
    }

    func sectionTitle(_ text: String, dormant: Bool = false) -> some View {
        let tint = dormant ? Theme.tTertiary : Theme.tSecondary
        return HStack(spacing: 5) {
            if dormant { Text("💤").font(.system(size: Theme.fontSize(10))) }
            Text(text).ink(11, tint, weight: .semibold)
        }
        .padding(.top, CGFloat(4))
    }

    /// 重名的项目名（如两个都叫 Tokei）；只有这些行才在名字后追加上级目录名。
    private var duplicateNames: Set<String> {
        var counts: [String: Int] = [:]
        for project in projects { counts[project.name, default: 0] += 1 }
        return Set(counts.filter { $0.value > 1 }.keys)
    }

    /// 上级目录名：~/Documents/项目/Tokei → 项目；层级不够时为空串。
    private func parentFolderName(_ path: String) -> String {
        let parts = path.split(separator: "/")
        guard parts.count >= 2 else { return "" }
        return String(parts[parts.count - 2])
    }

    /// 项目名；重名时后面接灰色的「 · 上级目录名」。
    private func nameLabel(_ p: TrailEntry, duplicated: Bool) -> Text {
        let title = Text(p.name).foregroundColor(Theme.tPrimary)
        let parent = duplicated ? parentFolderName(p.path) : ""
        if parent.isEmpty { return title }
        return title + Text(" · " + parent).foregroundColor(Theme.tTertiary).fontWeight(.regular)
    }

    /// 第一行：文件夹图标、项目名（重名时带上级目录）、用过的各工具色点。
    private func titleLine(_ p: TrailEntry, duplicated: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "folder.fill")
                .font(.system(size: Theme.fontSize(10), weight: .medium))
                .foregroundStyle(Theme.accent.opacity(0.9))
            nameLabel(p, duplicated: duplicated)
                .font(.system(size: Theme.fontSize(12), weight: .semibold))
                .lineLimit(1)
            ForEach(p.tools, id: \.self) { tool in
                Circle().fill(Theme.toolColor(for: tool)).frame(width: 5, height: 5)
            }
        }
    }

    /// 第三行里小字之间的圆点分隔。
    private var statDot: some View {
        Text("·").foregroundStyle(Theme.tTertiary).font(.system(size: Theme.fontSize(9)))
    }

    /// 第三行：最近活跃 · 会话数 · 花费 · 最常用模型。
    private func statsLine(_ p: TrailEntry) -> some View {
        HStack(spacing: 6) {
            Text(Fmt.agoText(p.lastActive)).ink(9, Theme.tTertiary)
            statDot
            Text(L("%@ 个会话", "\(p.sessions)")).ink(9, Theme.tTertiary)
            statDot
            moneyText(p.cost, p.costCNY)
                .font(.system(size: Theme.fontSize(9), weight: .medium))
                .foregroundStyle(Theme.tSecondary)
                .moneyTip(p.cost, p.costCNY)
            if !p.topModel.isEmpty {
                Text(Lingo.data(p.topModel))
                    .font(.num(Theme.fontSize(8)))
                    .foregroundStyle(Theme.tTertiary)
                    .lineLimit(1)
            }
        }
    }

    /// 项目里正在监听的本地端口，点一下在浏览器里打开。
    private func portChips(_ ports: [Int]) -> some View {
        ScrollView(.horizontal, showsIndicators: ports.count > 4) {
            HStack(spacing: 5) {
                ForEach(ports, id: \.self) { port in
                    Button {
                        if let url = URL(string: "http://localhost:\(port)") { NSWorkspace.shared.open(url) }
                    } label: {
                        HStack(spacing: 3) {
                            Circle().fill(.green).frame(width: 5, height: 5)
                            Text("localhost:\(port)")
                                .font(.num(Theme.fontSize(9), .medium))
                                .foregroundStyle(Theme.hermes)
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Theme.hermes.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(height: 22)
    }

    func projectRow(_ p: TrailEntry, isPinned: Bool, dupNames: Set<String>) -> some View {
        let rowShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let pinButton = Button { flipPin(p.path) } label: {
            Image(systemName: isPinned ? "star.fill" : "star")
                .font(.system(size: Theme.fontSize(10), weight: .medium))
                .foregroundStyle(isPinned ? Theme.qoder : Theme.tTertiary)
        }
        let details = VStack(alignment: .leading, spacing: 3) {
            titleLine(p, duplicated: dupNames.contains(p.name))
            Text((p.path as NSString).abbreviatingWithTildeInPath)
                .font(.num(Theme.fontSize(9)))
                .foregroundStyle(Theme.tTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
            statsLine(p)
            if let ports = p.ports, !ports.isEmpty { portChips(ports) }
        }
        return HStack(spacing: 9) {
            details
            Spacer(minLength: CGFloat(4))
            pinButton
                .buttonStyle(.plain)
                .tip(isPinned ? L("取消置顶") : L("置顶"))
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(rowShape.fill(Color.primary.opacity(0.04)))
        .contentShape(.rect)
        .onTapGesture { ProjectLauncher.terminal(p.path) }
        .contextMenu { rowMenu(for: p.path) }
    }

    @ViewBuilder
    private func rowMenu(for path: String) -> some View {
        Button(L("在终端打开")) { ProjectLauncher.terminal(path) }
        Button(L("在 Ghostty 打开")) { ProjectLauncher.ghostty(path) }
        Button(L("在 iTerm 打开")) { ProjectLauncher.iTerm(path) }
        Divider()
        Button(L("在 Finder 中显示")) { ProjectLauncher.reveal(path) }
        Button(L("用 VS Code 打开")) { ProjectLauncher.vscode(path) }
        Divider()
        Button(L("复制路径")) { ProjectLauncher.copy(path) }
    }

    /// 列表末尾的临时目录开关：收起时显示被隐藏的数量，展开后可再收起。搜索时不显示。
    @ViewBuilder
    func temporaryToggle(pinned: Set<String>) -> some View {
        let n = projects.filter { Self.isTemporary($0.path) && !pinned.contains($0.path) }.count
        if query.isEmpty, n > 0 {
            // 临时目录的行插在各个分组里（是筛选，不是一块折叠内容），按「列表行多了少了直接到位」的规则不做排版动画；
            // 箭头用统一折叠组件的那一个。
            Button {
                showTemporary.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text(showTemporary
                         ? L("隐藏临时目录项目")
                         : L("显示 %@ 个临时目录项目", "\(n)"))
                    DisclosureChevron(open: showTemporary, size: 8, color: Theme.tSecondary)
                }
                    .ink(10, Theme.tSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    var listFooter: some View {
        // 临时目录项目被折叠时，页脚的数量和最远日期也只算列表里看得到的。
        let counted = showTemporary ? projects : projects.filter { !Self.isTemporary($0.path) }
        let earliest = counted.compactMap({ Self.parseDate($0.lastActive) }).min()
        let earliestText = earliest.map { Self.dateFormatter.string(from: $0) } ?? "?"
        return Text(L("共 %@ 个项目 · 最远 %@", counted.count, earliestText))
            .font(.system(size: Theme.fontSize(9)))
            .foregroundStyle(Theme.tTertiary)
            .frame(maxWidth: CGFloat.infinity)
            .padding(.top, CGFloat(4))
    }

    private static var dateFormatter: DateFormatter { Fmt.ymdFormatter }

    static func parseDate(_ text: String) -> Date? {
        dateFormatter.date(from: text)
    }

    private func handleVisibilityChange(_ visible: Bool) {
        coordinator.isVisible = visible
        if visible {
            if !coordinator.hasCached || coordinator.loadFailed {
                loadData(silent: coordinator.hasCached, manual: true)
            }
        } else {
            cancelRetry()
        }
    }

    private func cancelRetry() {
        coordinator.retryWork?.cancel()
        coordinator.retryWork = nil
    }

    func loadData(silent: Bool = false, manual: Bool = true) {
        // 同一时刻只有一个在途请求，避免重试风暴。
        guard !inFlight else { return }
        cancelRetry()
        inFlight = true
        if manual {
            autoRetries = 0
            loadFailed = false
            coordinator.loadFailed = false
        }
        if !silent { loading = true }
        let generation = coordinator.generation
        let trimToken = trimModel.token
        Self.scanQueue.async {
            let result = UsageFeedLoader.runScriptRaw(args: ["--projects"], timeout: 90)
            // 成功返回空数组 = 真没有项目；退出码非 0、超时或解析失败 = 读取失败，不覆盖已有列表。
            let list: [TrailEntry]? = (result.exitCode == 0 && !result.timedOut)
                ? try? JSONDecoder().decode([TrailEntry].self, from: Data(result.stdout.utf8))
                : nil
            DispatchQueue.main.async {
                guard coordinator.isMounted,
                      coordinator.generation == generation,
                      trimModel.token == trimToken,
                      !(trimModel.isTrimmed && !RenderMode.offscreen) else { return }
                inFlight = false
                if let list {
                    cached = list
                    coordinator.hasCached = true
                    loadFailed = false
                    coordinator.loadFailed = false
                } else if RenderMode.offscreen {
                    // 离屏截图用假数据时采集器是关的，照旧显示空列表，不算读取失败。
                    cached = cached ?? []
                    coordinator.hasCached = true
                } else {
                    loadFailed = true
                    coordinator.loadFailed = true
                    fputs("Tokei projects failed: exit=\(result.exitCode) timeout=\(result.timedOut)\n", stderr)
                    if coordinator.isVisible {
                        scheduleRetry()
                    }
                }
                withAnimation(Motion.page) { loading = false }
            }
        }
    }

    /// 失败后 30 秒自动重试一次，最多 3 次；手动点刷新会重新计数。仅在页面与面板可见时调度和执行。
    private func scheduleRetry() {
        guard coordinator.isVisible, autoRetries < 3, !RenderMode.offscreen else { return }
        autoRetries += 1
        cancelRetry()
        let work = DispatchWorkItem {
            guard coordinator.isVisible, coordinator.loadFailed else { return }
            coordinator.retryWork = nil
            loadData(silent: coordinator.hasCached, manual: false)
        }
        coordinator.retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
            if !work.isCancelled { work.perform() }
        }
    }
}
