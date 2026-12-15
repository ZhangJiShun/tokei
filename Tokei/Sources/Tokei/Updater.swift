import Foundation
import AppKit
import TokeiUpdateSecurity

final class Updater: NSObject, ObservableObject, URLSessionDownloadDelegate {
    enum State: Equatable {
        case idle, checking, upToDate, available(String, URL, String), downloading(Double), installing, failed(String)
        static func == (lhs: State, rhs: State) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle), (.checking, .checking), (.upToDate, .upToDate), (.installing, .installing): return true
            case (.available(let a, _, _), .available(let b, _, _)): return a == b
            case (.downloading(let a), .downloading(let b)): return a == b
            case (.failed(let a), .failed(let b)): return a == b
            default: return false
            }
        }
    }

    static let releaseTag = "v2.0.0"
    static var currentVersion: String { releaseTag }

    /// 去哪个 GitHub 仓库的发布页查新版本、下载安装包。安装包里的 `TokeiUpdateRepo` 可以覆盖（换仓库时用）。
    static let defaultRepo = "ZhangJiShun/tokei"
    static let updateRepo: String = {
        let raw = Bundle.main.object(forInfoDictionaryKey: "TokeiUpdateRepo") as? String ?? defaultRepo
        let ok = raw.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil
        return ok ? raw : defaultRepo
    }()
    /// 安装包只认这个仓库发布页下面的下载地址，别的 GitHub 仓库不行。
    static func isTrustedDownload(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased() == "github.com"
            && url.path.lowercased().hasPrefix("/\(updateRepo.lowercased())/releases/download/")
    }
    static var releasePageURL: URL { URL(string: "https://github.com/\(updateRepo)/releases/latest")! }
    static let automaticCheckInterval: TimeInterval = 3600
    @Published var state: State = .idle
    /// 上次检查完成的时间（设置页显示用）。
    @Published private(set) var lastCheckedAt: Date?

    /// 用户选择跳过的版本；再出新版本时，版本号不同，提示自动恢复。
    @Published private(set) var skippedTag: String? = UserDefaults.standard.string(forKey: Updater.skippedTagKey)
    private static let skippedTagKey = "updater.skippedUpstreamTag"  // 键名沿用旧的，升级后已跳过的版本不丢

    /// 有新版本时的版本号（不管跳没跳过）；设置页提示用它。
    var availableUpdateTag: String? {
        if case .available(let tag, _, _) = state { return tag }
        return nil
    }

    /// 还需要提醒的版本号（已跳过的不算）；顶部箭头和底部标签圆点都用它。
    var pendingUpdateTag: String? {
        guard let tag = availableUpdateTag, tag != skippedTag else { return nil }
        return tag
    }

    func skipUpdate() {
        guard let tag = availableUpdateTag else { return }
        skippedTag = tag
        if !RenderMode.isOfflineShot { UserDefaults.standard.set(tag, forKey: Self.skippedTagKey) }
    }

    func restoreSkippedUpdate() {
        skippedTag = nil
        if !RenderMode.isOfflineShot { UserDefaults.standard.removeObject(forKey: Self.skippedTagKey) }
    }

    /// 离屏截图用：不联网，直接显示「有新版本」，可选已跳过。
    func usePreview(tag: String, skipped: Bool) {
        state = .available(tag, URL(string: "https://github.com/\(Updater.updateRepo)/releases/download/\(tag)/Tokei.dmg")!, "")
        skippedTag = skipped ? tag : nil
    }

    /// 只查自己仓库的 GitHub 发布页。查哪个仓库见 `updateRepo`。
    private let apiURLs: [URL] = [URL(string: "https://api.github.com/repos/\(Updater.updateRepo)/releases/latest")!]
    private var downloadTask: URLSessionDownloadTask?
    private var expectedSHA256: String?
    private var checkedReleases: [UpdateRelease] = []
    private var sawValidMetadata = false
    private var sawNewerIncompleteRelease = false
    private var lastCheckUserInitiated = false
    private var isCheckRunning = false
    /// 检查前已经查到的新版本：这次检查失败时退回它，不让提示消失。
    private var stateBeforeCheck: State?
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForResource = 300
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    static let shared = Updater()

    /// 检查新版本；查到后提示，点升级才下载安装。
    func checkForUpdate(userInitiated: Bool = false) {
        let alreadyAvailable = availableUpdateTag != nil
        guard !isCheckRunning, alreadyAvailable || state == .idle || state == .upToDate || {
            if case .failed = state { return true }; return false
        }() else { return }
        isCheckRunning = true
        lastCheckUserInitiated = userInitiated
        stateBeforeCheck = alreadyAvailable ? state : nil
        // 已有提示时，后台复查不动界面，免得箭头每小时闪一下。
        if !alreadyAvailable || userInitiated { state = .checking }
        checkedReleases = []
        sawValidMetadata = false
        sawNewerIncompleteRelease = false
        tryCheck(index: 0)
    }

    private func tryCheck(index: Int) {
        guard index < apiURLs.count else {
            isCheckRunning = false
            lastCheckedAt = Date()
            switch state {
            case .downloading, .installing: return
            default: break
            }
            if let release = UpdateSecurity.newestRelease(
                in: checkedReleases,
                newerThan: Self.currentVersion
            ) {
                stateBeforeCheck = nil
                state = .available(release.tag, release.downloadURL, release.sha256)
            } else if sawNewerIncompleteRelease {
                finishFailedCheck(L("更新信息不完整"))
            } else if sawValidMetadata {
                stateBeforeCheck = nil
                setTransientState(.upToDate, delay: 3)
            } else {
                finishFailedCheck(L("网络不可用"))
            }
            return
        }
        let apiURL = apiURLs[index]
        guard UpdateSecurity.isAllowedMetadataURL(apiURL) else {
            tryCheck(index: index + 1)
            return
        }
        var req = URLRequest(url: apiURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        session.dataTask(with: req) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      let responseURL = http.url,
                      UpdateSecurity.isAllowedMetadataURL(responseURL),
                      let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tag = UpdateSecurity.releaseTag(from: json) else {
                    self.tryCheck(index: index + 1)
                    return
                }
                self.sawValidMetadata = true
                if UpdateSecurity.isNewerVersion(tag, than: Self.currentVersion) {
                    if let release = UpdateSecurity.validatedRelease(from: json),
                       Self.isTrustedDownload(release.downloadURL) {
                        self.checkedReleases.append(release)
                    } else {
                        self.sawNewerIncompleteRelease = true
                    }
                }
                self.tryCheck(index: index + 1)
            }
        }.resume()
    }

    /// 手动检查失败要告诉用户；自动检查失败保持静默，下次定时再试。
    private func finishFailedCheck(_ message: String) {
        if lastCheckUserInitiated {
            setTransientState(.failed(message), delay: 5)
        } else {
            state = stateBeforeCheck ?? .idle
        }
    }

    private func setTransientState(_ nextState: State, delay: TimeInterval) {
        state = nextState
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            if self.state == nextState { self.state = self.stateBeforeCheck ?? .idle }
        }
    }

    func performUpdate() {
        guard case .available(_, let url, let sha256) = state,
              UpdateSecurity.isAllowedDownloadSourceURL(url),
              Self.isTrustedDownload(url) else {
            state = .failed(L("更新地址不受信任"))
            return
        }
        expectedSHA256 = sha256
        state = .downloading(0)
        downloadTask = session.downloadTask(with: url)
        downloadTask?.resume()
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let progress = totalBytesExpectedToWrite > 0
            ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            : 0
        state = .downloading(progress)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let finalURL = downloadTask.response?.url,
              UpdateSecurity.isAllowedDownloadResponseURL(finalURL) else {
            failDownload(L("更新地址不受信任"))
            return
        }
        guard let expectedSHA256 = expectedSHA256 else {
            failDownload(L("更新包缺少校验信息"))
            return
        }
        let actualSHA256: String
        do {
            actualSHA256 = try UpdateSecurity.sha256(of: location)
        } catch {
            failDownload(L("更新包校验失败"))
            return
        }
        guard actualSHA256 == expectedSHA256 else {
            failDownload(L("更新包校验失败"))
            return
        }

        let workspace: UpdateWorkspace
        do {
            workspace = try UpdateInstaller.createWorkspace()
        } catch {
            failDownload(L("创建更新目录失败"))
            return
        }
        do {
            try FileManager.default.moveItem(at: location, to: workspace.dmgURL)
        } catch {
            try? FileManager.default.removeItem(at: workspace.rootURL)
            failDownload(L("准备更新文件失败"))
            return
        }
        self.expectedSHA256 = nil
        self.downloadTask = nil
        install(workspace: workspace)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let redirectURL = request.url else {
            completionHandler(nil)
            return
        }
        let isDownload = task.taskIdentifier == downloadTask?.taskIdentifier
        let isAllowed = isDownload
            ? UpdateSecurity.isAllowedDownloadResponseURL(redirectURL)
            : UpdateSecurity.isAllowedMetadataURL(redirectURL)
        if !isAllowed, isDownload {
            failDownload(L("更新地址不受信任"))
        }
        completionHandler(isAllowed ? request : nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task.taskIdentifier == downloadTask?.taskIdentifier else { return }
        if let error = error {
            expectedSHA256 = nil
            downloadTask = nil
            if case .failed = state { return }
            state = .failed(error.localizedDescription)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                if case .failed = self?.state { self?.state = .idle }
            }
        }
    }

    private func failDownload(_ message: String) {
        expectedSHA256 = nil
        downloadTask = nil
        state = .failed(message)
    }

    // MARK: - Install

    private func install(workspace: UpdateWorkspace) {
        state = .installing
        let appURL = Bundle.main.bundleURL
        let backupURL = workspace.backupURL(for: appURL)
        do {
            try UpdateInstaller.script.write(
                to: workspace.scriptURL,
                atomically: true,
                encoding: .utf8
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: workspace.scriptURL.path
            )
        } catch {
            try? FileManager.default.removeItem(at: workspace.rootURL)
            state = .failed(L("准备安装脚本失败"))
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [
            workspace.scriptURL.path,
            workspace.dmgURL.path,
            workspace.mountURL.path,
            appURL.path,
            workspace.rootURL.path,
            backupURL.path,
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            try? FileManager.default.removeItem(at: workspace.rootURL)
            state = .failed(L("启动安装程序失败"))
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NSApp.terminate(nil)
        }
    }
}
