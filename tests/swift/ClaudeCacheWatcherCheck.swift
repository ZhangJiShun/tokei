import CoreServices
import Foundation

@main
struct ClaudeCacheWatcherCheck {
    static func main() {
        func check(_ c: Bool, _ m: String) { if !c { FileHandle.standardError.write(Data("FAIL: \(m)\n".utf8)); exit(1) } }
        typealias L = ClaudeAccountSwitchLogic
        let orgA = "a0a0a0a0-0000-4000-8000-000000000000"
        let orgB = "b0b0b0b0-0000-4000-8000-000000000000"
        func head(_ org: String, _ path: String = "skills/list-skills") -> Data {
            var data = Data([0x30, 0x5c, 0x72, 0xa7, 0x1b, 0x6d, 0xfb, 0xfc, 0x05, 0, 0, 0])
            data.append(Data("1/0/_dk_https://claude.ai https://claude.ai https://claude.ai/api/organizations/\(org)/\(path)".utf8))
            return data
        }

        // 只认 Chromium 缓存的条目文件。
        check(L.isCacheEntry("/private/x/Cache_Data/4f1e2d3c4b5a6978_0"), "entry _0")
        check(!L.isCacheEntry("/x/Cache_Data/4f1e2d3c4b5a6978_s"), "sparse _s")
        check(!L.isCacheEntry("/x/Cache_Data/index"), "index file")
        check(!L.isCacheEntry("/x/Cache_Data/.tmp_0"), "dot file")

        // 和当前账号不同的组织 ID 才算换号；大小写不敏感；没有组织 ID 的请求不算。
        check(L.switchedOrganization(heads: [head(orgA)], active: orgA) == nil, "same org")
        check(L.switchedOrganization(heads: [head(orgA)], active: orgA.uppercased()) == nil, "case-insensitive active")
        check(L.switchedOrganization(heads: [head(orgA.uppercased())], active: orgA) == nil, "case-insensitive request")
        check(L.switchedOrganization(heads: [head(orgA), head(orgB)], active: orgA) == orgB, "switch to B")
        check(L.switchedOrganization(heads: [head(orgB)], active: nil) == orgB, "no active yet")
        check(L.switchedOrganization(heads: [Data("https://claude.ai/api/bootstrap".utf8)], active: orgA) == nil, "no org")
        check(L.switchedOrganization(heads: [], active: orgA) == nil, "empty batch")
        // 组织 ID 不在开头 4KB 里（响应体里提到的）不算。
        var late = Data(repeating: 0x20, count: 5000); late.append(head(orgB))
        check(L.switchedOrganization(heads: [late], active: orgA) == nil, "org beyond 4KB")

        // 节流：两次触发至少隔 minTriggerGap；时钟倒退时放行。
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        check(L.shouldTrigger(lastTrigger: .distantPast, now: t0), "first trigger")
        check(!L.shouldTrigger(lastTrigger: t0, now: t0.addingTimeInterval(L.minTriggerGap - 1)), "throttled")
        check(L.shouldTrigger(lastTrigger: t0, now: t0.addingTimeInterval(L.minTriggerGap)), "gap passed")
        check(L.shouldTrigger(lastTrigger: t0, now: t0.addingTimeInterval(-60)), "clock went back")

        // 一个账号换号后到下一轮刷新之间：要求实时性的那两个参数不能被随手调大。
        check(L.settleDelay <= 2 && L.minTriggerGap <= 15, "latency budget")

        // FSEvents 丢事件 / 重扫标志必须作废目录遍历跳过缓存。
        let itemOnly = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)
        check(!L.shouldInvalidateCache(flags: itemOnly), "normal modified flag alone")
        for flag in [
            kFSEventStreamEventFlagMustScanSubDirs,
            kFSEventStreamEventFlagKernelDropped,
            kFSEventStreamEventFlagUserDropped,
            kFSEventStreamEventFlagRootChanged,
        ] {
            check(L.shouldInvalidateCache(flags: FSEventStreamEventFlags(flag)), "rescan flag \(flag)")
        }
        print("claude cache watcher checks passed")
    }
}
