import Foundation
import Combine

final class DashboardRepository: ObservableObject {
    static let shared = DashboardRepository()

    @Published private(set) var payloads: [String: DashboardPayload] = [:]
    private var loadedAt: [String: Date] = [:]
    private var inFlight: [String: Int] = [:]
    private var forcedReloadPending: Set<String> = []
    /// 最近一次读取失败的周期；成功后移除。视图据此结束骨架屏、显示失败状态。
    @Published private(set) var failedPeriods: Set<String> = []
    private var retryCount: [String: Int] = [:]
    private(set) var isVisible = false
    private var retryWorkItems: [String: DispatchWorkItem] = [:]
    private var memoryGeneration: Int = 0
    private let freshness: TimeInterval = 30

    func setVisible(_ visible: Bool) {
        guard isVisible != visible else { return }
        isVisible = visible
        if visible {
            retryCount.removeAll()
        } else {
            cancelPendingRetries()
        }
    }

    private func cancelPendingRetries() {
        retryWorkItems.values.forEach { $0.cancel() }
        retryWorkItems.removeAll()
    }

    /// 面板长时间关闭后释放已缓存的大型历史账本负载，下次打开用量页再按需加载。
    func clearMemoryCache() {
        memoryGeneration &+= 1
        inFlight.removeAll()
        cancelPendingRetries()
        forcedReloadPending.removeAll()
        payloads.removeAll()
        loadedAt.removeAll()
        failedPeriods.removeAll()
        retryCount.removeAll()
    }

    func payload(for period: WrappedPeriod) -> DashboardPayload? {
        payloads[period.rawValue]
    }

    /// 失败后 30 秒自动重试，最多 3 次；成功后计数清零。同一周期同一时刻只有一个在途请求（见 load），仅在页面与面板可见时重试。
    private func scheduleRetry(_ period: WrappedPeriod) {
        guard isVisible, !RenderMode.offscreen else { return }
        let key = period.rawValue
        let n = retryCount[key] ?? 0
        guard n < 3 else { return }
        retryCount[key] = n + 1
        retryWorkItems[key]?.cancel()
        let generation = memoryGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.memoryGeneration == generation,
                  self.isVisible,
                  self.failedPeriods.contains(key) else { return }
            self.retryWorkItems.removeValue(forKey: key)
            self.load(period, force: true)
        }
        retryWorkItems[key] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: work)
    }

    func load(_ period: WrappedPeriod, force: Bool = false) {
        let key = period.rawValue
        let pendingForcedReload = isVisible && forcedReloadPending.contains(key)
        if !force, !pendingForcedReload, !failedPeriods.contains(key),
           let loaded = loadedAt[key], Date().timeIntervalSince(loaded) < freshness {
            return
        }
        guard inFlight[key] == nil else {
            if force { forcedReloadPending.insert(key) }
            return
        }
        if force || pendingForcedReload {
            forcedReloadPending.remove(key)
        }
        failedPeriods.remove(key)
        let generation = memoryGeneration
        inFlight[key] = generation

        DispatchQueue.global(qos: .utility).async {
            let result = UsageFeedLoader.runScriptRaw(
                args: ["--dashboard", "--period", key],
                timeout: 30
            )
            let payload = result.exitCode == 0 && !result.timedOut
                ? try? JSONDecoder().decode(DashboardPayload.self, from: Data(result.stdout.utf8))
                : nil
            DispatchQueue.main.async {
                if self.inFlight[key] == generation {
                    self.inFlight.removeValue(forKey: key)
                }
                guard self.memoryGeneration == generation else { return }
                let shouldReload = self.isVisible && self.forcedReloadPending.remove(key) != nil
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

