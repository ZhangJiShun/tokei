import Foundation

/// 每分钟看一眼：哪些开了唤醒的账号该发一句话了。额度读数太旧或窗口刚重置时先重新读一次。
@MainActor
final class CodexWakeScheduler {
    static let shared = CodexWakeScheduler()
    private var timer: Timer?
    private var busy = false
    private let store = CodexAccountStore()

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
        Task { await tick() }
    }

    func tick(now: Date = Date()) async {
        guard !busy else { return }
        let config = store.loadWakeConfig()
        let ids = config.enabled.filter { $0.value }.map(\.key)
        guard !ids.isEmpty else { return }
        busy = true
        defer { busy = false }
        for id in ids where store.list().contains(where: { $0.id == id }) {
            var reading = store.loadReadings()[id]
            let stale = reading.map { now.timeIntervalSince($0.fetchedAt) > 15 * 60 || ($0.fiveResetAt.map { $0 <= now } ?? false) } ?? true
            if stale, let auth = store.authForQuota(id), let fresh = await CodexAccountQuota.fetch(authData: auth) {
                store.saveReading(fresh, for: id)
                reading = fresh
            }
            guard CodexWakeup.isDue(enabled: true, reading: reading, lastRun: config.lastRunAt[id], now: now) else { continue }
            let store = self.store
            _ = await Task.detached { store.wake(id, now: now) }.value
            if let auth = store.authForQuota(id), let fresh = await CodexAccountQuota.fetch(authData: auth) {
                store.saveReading(fresh, for: id)
            }
        }
    }
}
