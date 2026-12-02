import Foundation
import Combine

final class DashboardRepository: ObservableObject {
    static let shared = DashboardRepository()

    @Published private(set) var payloads: [String: DashboardPayload] = [:]
    private var loadedAt: [String: Date] = [:]
    private var inFlight: Set<String> = []
    private var forcedReloadPending: Set<String> = []
    /// 最近一次读取失败的周期；成功后移除。视图据此结束骨架屏、显示失败状态。
    @Published private(set) var failedPeriods: Set<String> = []
    private var retryCount: [String: Int] = [:]
    private let freshness: TimeInterval = 30

    /// 面板长时间关闭后释放已缓存的大型历史账本负载，下次打开用量页再按需加载。
    func clearMemoryCache() {
        payloads.removeAll()
        loadedAt.removeAll()
        failedPeriods.removeAll()
        retryCount.removeAll()
    }

    func payload(for period: WrappedPeriod) -> DashboardPayload? {
        payloads[period.rawValue]
    }

    /// 失败后 30 秒自动重试，最多 3 次；成功后计数清零。同一周期同一时刻只有一个在途请求（见 load）。
    private func scheduleRetry(_ period: WrappedPeriod) {
        let key = period.rawValue
        let n = retryCount[key] ?? 0
        guard n < 3 else { return }
        retryCount[key] = n + 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, self.failedPeriods.contains(key) else { return }
            self.load(period, force: true)
        }
    }

    func load(_ period: WrappedPeriod, force: Bool = false) {
        let key = period.rawValue
        if !force, let loaded = loadedAt[key], Date().timeIntervalSince(loaded) < freshness {
            return
        }
        guard inFlight.insert(key).inserted else {
            if force { forcedReloadPending.insert(key) }
            return
        }

        DispatchQueue.global(qos: .utility).async {
            let result = DataLoader.runScriptRaw(
                args: ["--dashboard", "--period", key],
                timeout: 30
            )
            let payload = result.exitCode == 0 && !result.timedOut
                ? try? JSONDecoder().decode(DashboardPayload.self, from: Data(result.stdout.utf8))
                : nil
            DispatchQueue.main.async {
                self.inFlight.remove(key)
                let shouldReload = self.forcedReloadPending.remove(key) != nil
                if let payload {
                    self.loadedAt[key] = Date()
                    self.retryCount[key] = 0
                    self.failedPeriods.remove(key)
                    self.payloads[key] = payload
                } else {
                    fputs("Tokei dashboard failed: exit=\(result.exitCode) timeout=\(result.timedOut)\n", stderr)
                    if !RenderMode.offscreen {
                        self.failedPeriods.insert(key)
                        self.scheduleRetry(period)
                    }
                }
                if shouldReload { self.load(period, force: true) }
            }
        }
    }
}

