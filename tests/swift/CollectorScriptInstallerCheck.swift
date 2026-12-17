import Foundation

private struct Mismatch: Error, CustomStringConvertible {
    let description: String
}

private func require(_ ok: Bool, _ label: String) throws {
    guard ok else { throw Mismatch(description: label) }
}

/// 临时沙盒：resources 当 App 包的 Resources，每个用例一个用户目录。
private struct Sandbox {
    let root: URL
    let resources: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokei-collector-installer-\(UUID().uuidString)")
        resources = root.appendingPathComponent("resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    func put(_ text: String, _ name: String, in dir: URL) throws {
        try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    func read(_ name: String, in dir: URL) -> String? {
        try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
    }

    func userDir(_ name: String) throws -> URL {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func sync(_ dir: URL, release: String) {
        CollectorScriptInstaller.sync(resourceDir: resources.path, userDir: dir, bundledRelease: release)
    }
}

private let pyz = "tokei-collector.pyz"
private let marker = "collector.version"

@main struct CollectorScriptInstallerCheck {
    static func main() throws -> Void {
        let box = try Sandbox()
        defer { box.cleanUp() }
        try box.put("bundled collector", pyz, in: box.resources)
        try box.put("{\"bundled\":1}", "pricing.json", in: box.resources)

        // 第一次装：放进采集器并记下版本；价格表没有就放一份
        let fresh = try box.userDir("fresh")
        box.sync(fresh, release: "v2.1.0")
        try require(box.read(pyz, in: fresh) == "bundled collector", "第一次应装上采集器")
        try require(box.read(marker, in: fresh) == "v2.1.0", "应记下装采集器的 App 版本")
        try require(box.read("pricing.json", in: fresh) == "{\"bundled\":1}", "没有价格表时应放一份")

        // 旧版本装的：换成随包的，版本记录跟着走；用户目录里已有的价格表不动
        let older = try box.userDir("older")
        try box.put("old collector", pyz, in: older)
        try box.put("v2.0.3", marker, in: older)
        try box.put("{\"user\":1}", "pricing.json", in: older)
        box.sync(older, release: "v2.1.0")
        try require(box.read(pyz, in: older) == "bundled collector", "旧版装的采集器应被替换")
        try require(box.read(marker, in: older) == "v2.1.0", "版本记录要跟着新采集器走")
        try require(box.read("pricing.json", in: older) == "{\"user\":1}", "已有的价格表不能被安装包盖掉")

        // 更新版本的 App 装的：不降级
        let newer = try box.userDir("newer")
        try box.put("future collector", pyz, in: newer)
        try box.put("v2.2.0", marker, in: newer)
        box.sync(newer, release: "v2.1.0")
        try require(box.read(pyz, in: newer) == "future collector", "更新的采集器不能被降级")
        try require(box.read(marker, in: newer) == "v2.2.0", "不降级时版本记录也不动")

        // 同版本重装（开发装机）：照样覆盖
        let same = try box.userDir("same")
        try box.put("yesterday's build", pyz, in: same)
        try box.put("v2.1.0", marker, in: same)
        box.sync(same, release: "v2.1.0")
        try require(box.read(pyz, in: same) == "bundled collector", "同版本应覆盖成随包的采集器")

        // 有文件但没有（或读不懂）版本记录：当作来历不明，换掉
        for (name, recorded) in [("no-marker", nil), ("garbled", "not-a-version")] as [(String, String?)] {
            let dir = try box.userDir(name)
            try box.put("unknown collector", pyz, in: dir)
            if let recorded { try box.put(recorded, marker, in: dir) }
            box.sync(dir, release: "v2.1.0")
            try require(box.read(pyz, in: dir) == "bundled collector", "\(name)：来历不明的采集器应被替换")
        }

        // 安装包里没有采集器（开发直接运行）：什么都不装，也不写版本记录
        let bare = try box.userDir("bare")
        try FileManager.default.removeItem(at: box.resources.appendingPathComponent(pyz))
        box.sync(bare, release: "v2.1.0")
        try require(box.read(pyz, in: bare) == nil, "包里没有采集器时不应装任何东西")
        try require(box.read(marker, in: bare) == nil, "没装就不该写版本记录")

        print("Collector script installer checks passed")
    }
}
