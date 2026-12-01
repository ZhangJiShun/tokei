import Foundation

/// AIHOT（aihot.news）公开接口的一次匿名请求。额外重置提醒和资讯页共用这一份：
/// 只许 https://aihot.news:443、不带 cookie / 凭据 / 缓存、跳转最多 5 次且每一跳都重新校验主机、
/// 正文边收边数（超过上限立即断开）、支持 ETag → 304、429 按 Retry-After 退避。
/// 正文由调用方在请求自己的串行队列上解码（`decode`），解码失败算 `.invalidData`。
enum AIHot {
    static let host = "aihot.news"
    /// 同一 IP 每小时合计约 150 次，超了 AIHOT 封一小时（429 + Retry-After）。
    static let rateLimitedInterval: TimeInterval = 60 * 60

    enum Failure: Error, Equatable {
        case network(Int), http(Int), invalidResponse, invalidData
    }

    struct Rejection: Error {
        let failure: Failure
        var retryAfter: TimeInterval?
    }

    /// 接口地址只在这里拼：路径段由调用方保证是白名单字符（见 `NewsStore.isSafePathSegment`）；拼不出来返回 nil，不强制解包。
    static func url(_ path: String) -> URL? { URL(string: "https://\(host)\(path)") }

    /// 复制注入的配置（测试用 URLProtocol 夹具），再强制关掉 cookie、凭据和缓存；注入的 session 绕不过请求自己的安全代理。
    static func sessionConfiguration(from session: URLSession?) -> URLSessionConfiguration {
        let config = session?.configuration ?? URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        return config
    }

    static func allowed(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https",
              url.host?.lowercased() == host,
              (url.port ?? 443) == 443,
              url.user == nil, url.password == nil else { return false }
        return true
    }

    /// 只认有限的秒数（"nan" / "inf" 会让节流比较永远为假，这个来源就再也不拉了），夹在 1 分钟到 1 小时之间。
    static func retryAfter(_ header: String?) -> TimeInterval {
        let seconds = header.flatMap(TimeInterval.init).flatMap { $0.isFinite ? $0 : nil }
        return min(max(seconds ?? rateLimitedInterval, 60), rateLimitedInterval)
    }
}

/// 一次请求、一个串行代理队列、最多保留 `byteLimit` 字节。结束时 invalidate session，同时释放它对代理的强引用。
final class AIHotRequest: NSObject, URLSessionDataDelegate {
    enum Outcome<Value> { case value(Value, etag: String?), notModified }

    private let url: URL
    private let etag: String?
    private let byteLimit: Int
    private let configuration: URLSessionConfiguration
    private let handle: (Result<Data?, AIHot.Rejection>, String?) -> Void
    private lazy var session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    private var body = Data()
    private var acceptedResponse = false
    private var notModified = false
    private var responseETag: String?
    private var finished = false
    private var redirectCount = 0

    /// `completion` 在请求自己的队列上回调；`.value` 已经过 `decode`。
    init<Value>(url: URL, etag: String?, byteLimit: Int, configuration: URLSessionConfiguration,
                decode: @escaping (Data) throws -> Value,
                completion: @escaping (Result<Outcome<Value>, AIHot.Rejection>) -> Void) {
        self.url = url
        self.etag = etag
        self.byteLimit = byteLimit
        self.configuration = configuration
        self.handle = { result, etag in
            switch result {
            case .failure(let rejection): completion(.failure(rejection))
            case .success(nil): completion(.success(.notModified))
            case .success(let data?):
                do { completion(.success(.value(try decode(data), etag: etag))) }
                catch { completion(.failure(AIHot.Rejection(failure: .invalidData))) }
            }
        }
    }

    func start() { session.dataTask(with: request(for: url)).resume() }

    // URLSession 的取消是线程安全的；所有响应状态都只在它的串行代理队列上读写。
    func cancel() { session.invalidateAndCancel() }

    private func request(for url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // 跳转后也保持匿名：不沿用跳转响应给的头或正文。
        request.setValue("Mozilla/5.0 (Macintosh) Tokei", forHTTPHeaderField: "User-Agent")
        if let etag, !etag.isEmpty { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        return request
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard !finished, AIHot.allowed(newRequest.url), redirectCount < 5 else {
            completionHandler(nil)
            finish(.failure(AIHot.Rejection(failure: .invalidResponse)))
            return
        }
        redirectCount += 1
        completionHandler(request(for: newRequest.url!))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard !finished else { completionHandler(.cancel); return }
        var rejection: AIHot.Rejection?
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 304, etag != nil, AIHot.allowed(http.url) {
                notModified = true
            } else if http.statusCode == 429 {
                rejection = AIHot.Rejection(failure: .http(429),
                                            retryAfter: AIHot.retryAfter(http.value(forHTTPHeaderField: "Retry-After")))
            } else if http.statusCode != 200 {
                rejection = AIHot.Rejection(failure: .http(http.statusCode))
            } else if !AIHot.allowed(http.url) || http.mimeType != "application/json" ||
                        http.expectedContentLength > Int64(byteLimit) {
                rejection = AIHot.Rejection(failure: .invalidResponse)
            }
            responseETag = http.value(forHTTPHeaderField: "ETag")
        } else {
            rejection = AIHot.Rejection(failure: .invalidResponse)
        }
        if let rejection {
            completionHandler(.cancel)
            finish(.failure(rejection))
        } else {
            acceptedResponse = true
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !finished else { return }
        // 追加之前先检查：Content-Length 缺失或不准、解压后的字节都算在内。
        guard acceptedResponse, data.count <= byteLimit - body.count else {
            finish(.failure(AIHot.Rejection(failure: .invalidResponse)))
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finished else { return }
        if let error {
            finish(.failure(AIHot.Rejection(failure: .network((error as NSError).code))))
        } else if !acceptedResponse {
            finish(.failure(AIHot.Rejection(failure: .invalidResponse)))
        } else if notModified {
            finish(.success(nil))
        } else {
            finish(.success(body))
        }
    }

    private func finish(_ result: Result<Data?, AIHot.Rejection>) {
        guard !finished else { return }
        finished = true
        let etag = responseETag
        body = Data()
        session.invalidateAndCancel()
        handle(result, etag)
    }
}
