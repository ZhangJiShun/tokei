import Foundation
import TokeiUpdateSecurity

/// 更新的网络往来：读「最新发布」接口、下载安装包。所有回调都在主线程。
/// 跳转逐个过白名单：接口只许留在 api.github.com，下载只许去 github.com 和 GitHub 发布文件域名；
/// 下载被引到别处时直接取消，不再收后面的数据。
final class UpdateTransfer: NSObject, URLSessionDownloadDelegate {
    enum DownloadResult {
        /// 下载完成：临时文件位置（回调返回后就会被删）和最终落地的地址。
        case saved(URL, URL?)
        /// 中途被跳转到白名单以外的地址，已取消。
        case refused
        /// 网络等原因失败，带系统给的说明。
        case failed(String)
    }

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForResource = 300
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    private var download: URLSessionDownloadTask?
    private var onProgress: (Double) -> Void = { _ in }
    private var onFinished: (DownloadResult) -> Void = { _ in }

    // MARK: 最新发布

    /// 读到 2xx、最终地址仍在 api.github.com、内容是 JSON 对象时回传它；其余回传 nil。
    func fetchLatestRelease(_ url: URL, completion: @escaping ([String: Any]?) -> Void) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        session.dataTask(with: request) { body, response, _ in
            var object: [String: Any]?
            if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let landed = http.url, UpdateSecurity.isAllowedMetadataURL(landed), let body {
                object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            }
            DispatchQueue.main.async { completion(object) }
        }.resume()
    }

    // MARK: 安装包

    func download(_ url: URL, progress: @escaping (Double) -> Void, finished: @escaping (DownloadResult) -> Void) {
        download?.cancel()
        onProgress = progress
        onFinished = finished
        let task = session.downloadTask(with: url)
        download = task
        task.resume()
    }

    /// 结束当前下载并只报一次结果；之后这个任务再来的回调都不理。
    private func conclude(_ task: URLSessionTask, _ result: DownloadResult) {
        guard task === download else { return }
        download = nil
        let finished = onFinished
        onProgress = { _ in }
        onFinished = { _ in }
        finished(result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard downloadTask === download else { return }
        onProgress(totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : 0)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // 404、500 之类的页面也会被「下载完成」，不拿去算哈希，直接按出错报。
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            conclude(downloadTask, .failed(HTTPURLResponse.localizedString(forStatusCode: http.statusCode)))
            return
        }
        conclude(downloadTask, .saved(location, downloadTask.response?.url))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        conclude(task, .failed(error.localizedDescription))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let isDownload = task === download
        let allowed = request.url.map {
            isDownload ? UpdateSecurity.isAllowedDownloadResponseURL($0) : UpdateSecurity.isAllowedMetadataURL($0)
        } ?? false
        guard allowed else {
            completionHandler(nil)
            if isDownload {
                conclude(task, .refused)
                task.cancel()
            }
            return
        }
        completionHandler(request)
    }
}
