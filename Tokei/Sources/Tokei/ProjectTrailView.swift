import SwiftUI
import AppKit
import TokeiUpdateSecurity

struct TrailProject: Codable, Identifiable {
    var path: String
    var name: String
    var last_active: String
    var sessions: Int
    var tokens: Int
    var cost_cny: Double? = nil
    var cost: Double
    var top_model: String
    var tools: [String]
    var ports: [Int]?
    var id: String { path }
}

final class ProjectTrailSelectionState: ObservableObject {
    @Published var query = ""
    @Published var showTemporary = false
    @Published var sortByUsage = false
}

struct ProjectTrailView: View {
    private final class LoadCoordinator {
        var isMounted = false
        var isVisible = false
        var hasCached = false
        var loadFailed = false
        var generation = 0
        var retryWork: DispatchWorkItem?
    }

    @Binding var cached: [TrailProject]?
    @ObservedObject var trimModel: PanelTrimModel
    @ObservedObject private var selection: ProjectTrailSelectionState
    @State private var loading = false
    @State private var inFlight = false
    @State private var loadFailed = false
    @State private var autoRetries = 0
    @State private var coordinator = LoadCoordinator()
    @Environment(\.tokeiPanelVisible) private var panelVisible
    @Environment(\.tokeiPageActive) private var pageActive
    @AppStorage("pinnedProjects") private var pinnedRaw = ""
    /// 隐藏项目名（和用量页「项目排行」同一个开关）。
    @AppStorage("hideProjects") private var hideProjects = false

    init(cached: Binding<[TrailProject]?>,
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

    private var projects: [TrailProject] { cached ?? [] }

    private var pinned: Set<String> {
        Set(pinnedRaw.split(separator: "\n").map(String.init))
    }

    private func togglePin(_ path: String) {
        var s = pinned
        if s.contains(path) { s.remove(path) } else { s.insert(path) }
        pinnedRaw = s.sorted().joined(separator: "\n")
    }

    /// 临时目录里的项目（系统临时文件夹、测试或脚本跑出来的），默认不在项目页列出。
    static func isTemporary(_ path: String) -> Bool {
        ["/private/tmp/", "/tmp/", "/private/var/folders/", "/var/folders/"]
            .contains { path.hasPrefix($0) }
    }

    /// 搜索时不隐藏，让用户能搜到；置顶的项目也不隐藏。
    private func isHiddenTemporary(_ p: TrailProject, pinned: Set<String>) -> Bool {
        !showTemporary && !pinned.contains(p.path) && Self.isTemporary(p.path)
    }

    private func filtered(pinned: Set<String>) -> [TrailProject] {
        let q = query.lowercased()
        let list = projects.filter { p in
            if q.isEmpty { return !isHiddenTemporary(p, pinned: pinned) }
            return p.name.lowercased().contains(q) || p.path.lowercased().contains(q)
        }
        return list.sorted { a, b in
            let ap = pinned.contains(a.path), bp = pinned.contains(b.path)
            if ap != bp { return ap }
            if sortByUsage, a.tokens != b.tokens { return a.tokens > b.tokens }
            return a.last_active > b.last_active
        }
    }

    private enum Group: String, CaseIterable { case pinned, today, week, earlier, dormant }

    private func group(for p: TrailProject, pinned: Set<String>, cal: Calendar, today: Date) -> Group {
        if pinned.contains(p.path) { return .pinned }
        guard let d = Self.parseDate(p.last_active) else { return .dormant }
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: today).day ?? 999
        if days == 0 { return .today }
        if days <= 7 { return .week }
        if days > 14 { return .dormant }
        return .earlier
    }

    private func groupLabel(_ g: Group) -> String {
        switch g {
        case .pinned: return L("置顶")
        case .today: return L("今天")
        case .week: return L("本周")
        case .earlier: return L("更早")
        case .dormant: return L("沉睡")
        }
    }

    var body: some View {
        // 切页会重建此视图；按需构建和布局项目行，减少首屏工作。
        LazyVStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Text(L("项目"))
                    .font(.system(size: Theme.fontSize(15), weight: .bold))
                    .foregroundStyle(Theme.tPrimary)
                Spacer()
                Button {
                    withAnimation(Motion.expand) { hideProjects.toggle() }
                } label: {
                    Image(systemName: hideProjects ? "eye.slash.fill" : "eye")
                        .font(.system(size: Theme.fontSize(10), weight: .medium))
                        .foregroundStyle(Theme.tTertiary)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.primary.opacity(0.06)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .tip(hideProjects ? L("显示项目名") : L("隐藏项目名"))
                Button { loadData() } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: Theme.fontSize(10), weight: .medium))
                        .foregroundStyle(Theme.tTertiary)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.primary.opacity(0.06)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .tip(L("刷新"))
            }
            searchBar
            HStack(spacing: 8) {
                ChoiceSegmented(options: [(id: false, label: L("最近")), (id: true, label: L("用量最多"))],
                                selection: $selection.sortByUsage)
                    .frame(width: 170)
                Spacer()
            }
            if hideProjects {
                Text(L("已隐藏 %@ 个项目", projects.count))
                    .font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
            } else if cached == nil && loadFailed && !loading {
                // 读取失败且没有旧数据：不要一直转骨架屏，也不要说「没有项目」。
                HStack { Spacer(); Text(L("加载失败")).font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tTertiary); Spacer() }
                    .frame(height: 80)
            } else if loading || cached == nil {
                VStack(spacing: 8) {
                    SkeletonBlock(height: 84); SkeletonBlock(height: 84); SkeletonBlock(height: 84); SkeletonBlock(height: 84)
                }
                .transition(.opacity)
            } else {
                // 同次构建只拆一次置顶列表、排一次序；分组共享当天边界。
                let pins = pinned
                let list = filtered(pinned: pins)
                if list.isEmpty {
                    HStack { Spacer(); Text(L("无匹配项目")).font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tTertiary); Spacer() }
                        .frame(height: 80)
                } else {
                    let cal = Calendar.current
                    let today = cal.startOfDay(for: Date())
                    let grouped = sortByUsage
                        ? [Group.pinned: list]
                        : Dictionary(grouping: list, by: { group(for: $0, pinned: pins, cal: cal, today: today) })
                    // 行依次浮现：次序按显示顺序数，前 6 行错开，后面的和第 6 行同时。
                    let dupNames = duplicateNames
                    let order = Dictionary(Group.allCases.flatMap { grouped[$0] ?? [] }.enumerated().map { ($1.id, $0) },
                                           uniquingKeysWith: { first, _ in first })
                    ForEach(Group.allCases, id: \.self) { g in
                        if let items = grouped[g], !items.isEmpty {
                            if !sortByUsage {
                                sectionHeader(groupLabel(g), dormant: g == .dormant)
                                    .staggerIn(order[items[0].id] ?? 0)
                            }
                            ForEach(items) { p in
                                projectRow(p, isPinned: pins.contains(p.path), dupNames: dupNames)
                                    .staggerIn(order[p.id] ?? 0)
                            }
                        }
                    }
                    footer.staggerIn(Motion.staggerLimit)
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

    var searchBar: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: Theme.fontSize(10), weight: .medium))
                .foregroundStyle(Theme.tTertiary)
            TextField(L("搜索项目…"), text: $selection.query)
                .font(.system(size: Theme.fontSize(11)))
                .textFieldStyle(.plain)
                .foregroundStyle(Theme.tPrimary)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.primary.opacity(0.06)))
    }

    func sectionHeader(_ title: String, dormant: Bool = false) -> some View {
        HStack(spacing: 5) {
            if dormant {
                Text("💤").font(.system(size: Theme.fontSize(10)))
            }
            Text(title)
                .font(.system(size: Theme.fontSize(11), weight: .semibold))
                .foregroundStyle(dormant ? Theme.tTertiary : Theme.tSecondary)
        }
        .padding(.top, 4)
    }

    /// 名字重复的项目（如两个都叫 Tokei）的名字集合；只有这些行才追加上级目录名。
    private var duplicateNames: Set<String> {
        var counts: [String: Int] = [:]
        for p in projects { counts[p.name, default: 0] += 1 }
        return Set(counts.filter { $0.value >= 2 }.keys)
    }

    /// 路径的上级目录名：/Users/jason/Documents/项目/Tokei → 项目；段数不足返回空串。
    private func parentFolderName(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return "" }
        return String(parts[parts.count - 2])
    }

    /// 项目名；重名时后面接灰色的「 · 上级目录名」。
    private func nameLabel(_ p: TrailProject, duplicated: Bool) -> Text {
        let main = Text(p.name).foregroundColor(Theme.tPrimary)
        let parent = duplicated ? parentFolderName(p.path) : ""
        guard !parent.isEmpty else { return main }
        return main + Text(" · " + parent).foregroundColor(Theme.tTertiary).fontWeight(.regular)
    }

    func projectRow(_ p: TrailProject, isPinned: Bool, dupNames: Set<String>) -> some View {
        HStack(spacing: 9) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: Theme.fontSize(10), weight: .medium))
                        .foregroundStyle(Theme.accent.opacity(0.9))
                    nameLabel(p, duplicated: dupNames.contains(p.name))
                        .font(.system(size: Theme.fontSize(12), weight: .semibold))
                        .lineLimit(1)
                    ForEach(p.tools, id: \.self) { t in
                        Circle().fill(toolColor(t)).frame(width: 5, height: 5)
                    }
                }
                Text(abbreviatePath(p.path))
                    .font(.num(Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(Fmt.relativeDate(p.last_active))
                        .font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
                    Text("·").foregroundStyle(Theme.tTertiary).font(.system(size: Theme.fontSize(9)))
                    Text(L("%@ 个会话", "\(p.sessions)"))
                        .font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
                    Text("·").foregroundStyle(Theme.tTertiary).font(.system(size: Theme.fontSize(9)))
                    moneyText(p.cost, p.cost_cny)
                        .font(.system(size: Theme.fontSize(9), weight: .medium)).foregroundStyle(Theme.tSecondary)
                        .moneyTip(p.cost, p.cost_cny)
                    if !p.top_model.isEmpty {
                        Text(L10n.data(p.top_model))
                            .font(.num(Theme.fontSize(8)))
                            .foregroundStyle(Theme.tTertiary)
                            .lineLimit(1)
                    }
                }
                if let ports = p.ports, !ports.isEmpty {
                    ScrollView(.horizontal, showsIndicators: ports.count > 4) {
                        HStack(spacing: 5) {
                            ForEach(ports, id: \.self) { port in
                                Button {
                                    if let url = URL(string: "http://localhost:\(port)") {
                                        NSWorkspace.shared.open(url)
                                    }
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
            }
            Spacer(minLength: 4)
            Button { togglePin(p.path) } label: {
                Image(systemName: isPinned ? "star.fill" : "star")
                    .font(.system(size: Theme.fontSize(10), weight: .medium))
                    .foregroundStyle(isPinned ? Theme.qoder : Theme.tTertiary)
            }
            .buttonStyle(.plain)
            .tip(isPinned ? L("取消置顶") : L("置顶"))
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.primary.opacity(0.04)))
        .contentShape(Rectangle())
        .onTapGesture { openInTerminal(p.path) }
        .contextMenu {
            Button(L("在终端打开")) { openInTerminal(p.path) }
            Button(L("在 Ghostty 打开")) { openInGhostty(p.path) }
            Button(L("在 iTerm 打开")) { openInITerm(p.path) }
            Divider()
            Button(L("在 Finder 中显示")) { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: p.path) }
            Button(L("用 VS Code 打开")) { openInVSCode(p.path) }
            Divider()
            Button(L("复制路径")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(p.path, forType: .string)
            }
        }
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
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    var footer: some View {
        // 临时目录项目被折叠时，页脚的数量和最远日期也只算列表里看得到的。
        let counted = showTemporary ? projects : projects.filter { !Self.isTemporary($0.path) }
        let earliest = counted.compactMap({ Self.parseDate($0.last_active) }).min()
        let earliestStr = earliest.map { Self.dateFormatter.string(from: $0) } ?? "?"
        return Text(L("共 %@ 个项目 · 最远 %@", counted.count, earliestStr))
            .font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
            .frame(maxWidth: .infinity)
            .padding(.top, 4)
    }

    // MARK: - Helpers

    func toolColor(_ t: String) -> Color {
        Theme.toolColor(for: t)
    }

    func abbreviatePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) { return "~" + path.dropFirst(home.count) }
        return path
    }

    func openInTerminal(_ path: String) {
        let command = "cd -- \(ShellEscaping.singleQuoted(path))"
        runAppleScript(
            """
            on run argv
                tell application "Terminal"
                    do script (item 1 of argv)
                    activate
                end tell
            end run
            """,
            argument: command
        )
    }

    func openInGhostty(_ path: String) {
        // GUI App 的 PATH 里没有 homebrew，`env ghostty` 找不到；用 open -a 按应用名打开该目录。
        openWithApp("Ghostty", path)
    }

    /// `/usr/bin/open -a <应用> <路径>`；失败（应用未安装、路径不存在等）写到 stderr，不静默吞掉。
    private func openWithApp(_ app: String, _ path: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", app, path]
        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = FileHandle.nullDevice
        proc.terminationHandler = { p in
            guard p.terminationStatus != 0 else { return }
            let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            fputs("Tokei open -a \(app) failed: status=\(p.terminationStatus) \(msg)\n", stderr)
        }
        do { try proc.run() } catch {
            fputs("Tokei open -a \(app) failed to launch: \(error.localizedDescription)\n", stderr)
        }
    }

    func openInITerm(_ path: String) {
        let shellCommand = "cd -- \(ShellEscaping.singleQuoted(path)) && exec /bin/zsh"
        let launchCommand = "/bin/zsh -c \(ShellEscaping.singleQuoted(shellCommand))"
        runAppleScript(
            """
            on run argv
                tell application "iTerm"
                    create window with default profile command (item 1 of argv)
                    activate
                end tell
            end run
            """,
            argument: launchCommand
        )
    }

    private func runAppleScript(_ source: String, argument: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", source, argument]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
    }

    func openInVSCode(_ path: String) {
        openWithApp("Visual Studio Code", path)
    }

    private static var dateFormatter: DateFormatter { Fmt.ymdFormatter }

    static func parseDate(_ s: String) -> Date? {
        dateFormatter.date(from: s)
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
        DispatchQueue.global(qos: .utility).async {
            let result = DataLoader.runScriptRaw(args: ["--projects"], timeout: 90)
            // 成功返回空数组 = 真没有项目；退出码非 0、超时或解析失败 = 读取失败，不覆盖已有列表。
            let list: [TrailProject]? = (result.exitCode == 0 && !result.timedOut)
                ? try? JSONDecoder().decode([TrailProject].self, from: Data(result.stdout.utf8))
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
