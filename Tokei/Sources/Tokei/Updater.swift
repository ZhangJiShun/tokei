import AppKit
import Foundation
import TokeiUpdateSecurity

/// App 自更新：定时（和设置页手动）查自己仓库 GitHub 的「最新发布」，有新版本就提示；
/// 用户点升级才下载，核对校验和后交给换包脚本（见 TokeiUpdateSecurity 的 UpdateHandoff）。
/// 网络往来在 `UpdateTransfer`，这里只管状态。
final class Updater: ObservableObject {
    enum State {
        case idle
        case checking
        case upToDate
        /// 版本号、安装包地址、安装包的 SHA-256。
        case available(String, URL, String)
        case downloading(Double)
        case installing
        case failed(String)

        /// 「有新版本」只按版本号算相等：后台复查到同一个版本，界面不算变了。
        static func == (lhs: State, rhs: State) -> Bool { lhs.identity == rhs.identity }

        private var identity: String {
            switch self {
            case .idle: return "idle"
            case .checking: return "checking"
            case .upToDate: return "upToDate"
            case .available(let tag, _, _): return "available " + tag
            case .downloading(let fraction): return "downloading \(fraction)"
            case .installing: return "installing"
            case .failed(let message): return "failed " + message
            }
        }
    }

    // MARK: 版本与仓库

    /// 本机版本。打包脚本和发布脚本从这一行读版本号，改格式要一起改。
    static let releaseTag = "v2.0.2"
    static var currentVersion: String { releaseTag }

    /// 去哪个 GitHub 仓库查新版本、下载安装包。安装包 Info.plist 里的 `TokeiUpdateRepo` 可以换掉它（不合格式就不认）。
    static let defaultRepo = "ZhangJiShun/TokenGlass"
    static let updateRepo = UpdateSecurity.repository(
        Bundle.main.object(forInfoDictionaryKey: "TokeiUpdateRepo") as? String, fallback: defaultRepo)

    /// 安装包只认 `updateRepo` 发布页下面的 .dmg，别的仓库、别的路径都不行。
    static func isTrustedDownload(_ url: URL) -> Bool {
        UpdateSecurity.isReleaseAsset(url, repo: updateRepo)
    }

    static var releasePageURL: URL { URL(string: "https://github.com/\(updateRepo)/releases/latest")! }
    static let automaticCheckInterval: TimeInterval = 3600

    static let shared = Updater()

    // MARK: 状态

    @Published var state = State.idle
    /// 上次查完的时间（设置页显示，自动检查按它排期）。
    @Published private(set) var lastCheckedAt: Date?
    /// 用户跳过的版本。再出更新的版本时版本号不同，提示自然回来。
    @Published private(set) var skippedTag: String? = UserDefaults.standard.string(forKey: Updater.skippedTagKey)
    /// 键名沿用最早的写法，升级后已跳过的版本不丢。
    private static let skippedTagKey = "updater.skippedUpstreamTag"

    /// 查到的新版本号（跳没跳过都算）。设置页用它。
    var availableUpdateTag: String? {
        guard case .available(let tag, _, _) = state else { return nil }
        return tag
    }

    /// 还要提醒的新版本号（跳过的不算）。顶部箭头、底部「设置」圆点用它。
    var pendingUpdateTag: String? {
        availableUpdateTag.flatMap { $0 == skippedTag ? nil : $0 }
    }

    private let transfer = UpdateTransfer()
    private var checkInFlight = false
    private var checkIsManual = false
    /// 开查前已经在提示的新版本：这次查失败就退回它，提示不消失。
    private var fallbackState: State?
    /// 正在下载的安装包应有的 SHA-256。
    private var expectedDigest: String?

    // MARK: 跳过 / 预览

    func skipUpdate() {
        guard let tag = availableUpdateTag else { return }
        skippedTag = tag
        if !RenderMode.isOfflineShot { UserDefaults.standard.set(tag, forKey: Self.skippedTagKey) }
    }

    func restoreSkippedUpdate() {
        skippedTag = nil
        if !RenderMode.isOfflineShot { UserDefaults.standard.removeObject(forKey: Self.skippedTagKey) }
    }

    /// 离屏截图用：不联网，直接摆出「有新版本」（可选已跳过）。
    func usePreview(tag: String, skipped: Bool) {
        let asset = URL(string: "https://github.com/\(Self.updateRepo)/releases/download/\(tag)/Tokei.dmg")!
        state = .available(tag, asset, "")
        skippedTag = skipped ? tag : nil
    }

    // MARK: 检查

    /// 查一次最新发布。自动检查失败不打扰（下个周期再查）；手动检查失败提示 5 秒。
    func checkForUpdate(userInitiated byUser: Bool = false) {
        guard !checkInFlight, mayStartCheck else { return }
        checkInFlight = true
        checkIsManual = byUser
        let alreadyOffered = availableUpdateTag != nil
        fallbackState = alreadyOffered ? state : nil
        // 已经在提示新版本时，后台复查不动界面，免得箭头每小时闪一下。
        if byUser || !alreadyOffered { state = .checking }

        guard let api = UpdateSecurity.latestReleaseAPI(repo: Self.updateRepo),
              UpdateSecurity.isAllowedMetadataURL(api) else {
            finishCheck(nil)
            return
        }
        transfer.fetchLatestRelease(api) { [weak self] json in self?.finishCheck(json) }
    }

    /// 空闲、已是最新、上次失败时可以查；正在提示新版本时也要接着查，否则跳过之后发现不了更新的版本。
    private var mayStartCheck: Bool {
        switch state {
        case .idle, .upToDate, .failed, .available: return true
        case .checking, .downloading, .installing: return false
        }
    }

    private func finishCheck(_ json: [String: Any]?) {
        checkInFlight = false
        lastCheckedAt = Date()
        switch state {
        case .downloading, .installing: return   // 查的途中用户已经点了升级
        default: break
        }
        let outcome = json.flatMap {
            UpdateSecurity.evaluate(latest: $0, currentVersion: Self.currentVersion, repo: Self.updateRepo)
        }
        switch outcome {
        case .newer(let release):
            fallbackState = nil
            state = .available(release.tag, release.downloadURL, release.sha256)
        case .upToDate:
            fallbackState = nil
            flash(.upToDate, seconds: 3)
        case .incomplete:
            checkFailed(L("更新信息不完整"))
        case nil:
            checkFailed(L("网络不可用"))
        }
    }

    private func checkFailed(_ message: String) {
        if checkIsManual {
            flash(.failed(message), seconds: 5)
        } else {
            state = fallbackState ?? .idle
        }
    }

    /// 摆出一个短暂状态，到点还是它就退回开查前的样子。
    private func flash(_ shown: State, seconds: TimeInterval) {
        state = shown
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.state == shown else { return }
            self.state = self.fallbackState ?? .idle
        }
    }

    // MARK: 下载与安装

    func performUpdate() {
        guard case .available(_, let url, let digest) = state,
              UpdateSecurity.isAllowedDownloadSourceURL(url), Self.isTrustedDownload(url) else {
            state = .failed(L("更新地址不受信任"))
            return
        }
        guard !digest.isEmpty else {
            state = .failed(L("更新包缺少校验信息"))
            return
        }
        expectedDigest = digest
        state = .downloading(0)
        transfer.download(url, progress: { [weak self] fraction in
            self?.state = .downloading(fraction)
        }, finished: { [weak self] result in
            self?.downloadFinished(result)
        })
    }

    private func downloadFinished(_ result: UpdateTransfer.DownloadResult) {
        let digest = expectedDigest
        expectedDigest = nil
        switch result {
        case .refused:
            state = .failed(L("更新地址不受信任"))
        case .failed(let message):
            // 网络错误提示 5 秒后收起，回到可以重新检查的空闲状态。
            let shown = State.failed(message)
            state = shown
            let hideAt = DispatchTime.now() + 5
            DispatchQueue.main.asyncAfter(deadline: hideAt) { [weak self] in
                guard let self, self.state == shown else { return }
                self.state = .idle
            }
        case .saved(let file, let finalURL):
            guard let finalURL, UpdateSecurity.isAllowedDownloadResponseURL(finalURL) else {
                state = .failed(L("更新地址不受信任"))
                return
            }
            guard let digest else {
                state = .failed(L("更新包缺少校验信息"))
                return
            }
            guard (try? UpdateSecurity.sha256(of: file)) == digest else {
                state = .failed(L("更新包校验失败"))
                return
            }
            stage(file)
        }
    }

    /// 核对过的安装包挪进一次性私有目录，然后开始换包。必须在下载回调里同步做完：回调一返回临时文件就会被删。
    private func stage(_ file: URL) {
        guard let workspace = try? UpdateInstaller.createWorkspace() else {
            state = .failed(L("创建更新目录失败"))
            return
        }
        guard (try? FileManager.default.moveItem(at: file, to: workspace.dmgURL)) != nil else {
            abandon(workspace, L("准备更新文件失败"))
            return
        }
        install(from: workspace)
    }

    /// 换包没能开始：删掉这次的私有目录，报错。
    private func abandon(_ workspace: UpdateWorkspace, _ message: String) {
        _ = try? FileManager.default.removeItem(at: workspace.rootURL)
        state = .failed(message)
    }

    private func install(from workspace: UpdateWorkspace) {
        state = .installing
        guard (try? UpdateInstaller.writeScript(into: workspace)) != nil else {
            abandon(workspace, L("准备安装脚本失败"))
            return
        }
        let installer = Process()
        installer.executableURL = URL(fileURLWithPath: "/bin/bash")
        installer.arguments = workspace.scriptArguments(replacing: Bundle.main.bundleURL)
        installer.standardOutput = FileHandle.nullDevice
        installer.standardError = FileHandle.nullDevice
        guard (try? installer.run()) != nil else {
            abandon(workspace, L("启动安装程序失败"))
            return
        }
        // 脚本会先等一秒再动手；这里稍等让它起来，然后退出把位置让出来。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
    }
}

extension Updater.State: Equatable {}
