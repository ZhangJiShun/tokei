import Foundation

/// 把 App 包里的单文件采集器和价格表装到 ~/.tokei，供命令行和其他设备的同步脚本使用。
/// App 自己运行包内的 collector 目录，不读这里的副本。
public enum CollectorScriptInstaller {
    public static let collectorName = "tokei-collector.pyz"
    static let markerName = "collector.version"

    public static func sync(resourceDir: String, userDir: URL, bundledRelease: String) {
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: userDir, withIntermediateDirectories: true)
        installCollector(resourceDir: resourceDir, userDir: userDir, bundledRelease: bundledRelease)
        // 价格表只在没有时放一份：用户目录里的可能被核价更新过，不能被安装包里的旧表盖掉
        for name in ["pricing.json", "pricing_overrides.json"] {
            let source = (resourceDir as NSString).appendingPathComponent(name)
            let destination = userDir.appendingPathComponent(name).path
            if fileManager.fileExists(atPath: source), !fileManager.fileExists(atPath: destination) {
                try? fileManager.copyItem(atPath: source, toPath: destination)
            }
        }
    }

    /// 只升不降：已装的采集器来自更新版本的 App（collector.version 记的版本严格更高）时不覆盖，
    /// 免得同时装着新旧两版 App、旧版启动时把采集器降级。同版本照样覆盖（开发装机版本号不变、代码会变）。
    static func installCollector(resourceDir: String, userDir: URL, bundledRelease: String) {
        let fileManager = FileManager.default
        let source = (resourceDir as NSString).appendingPathComponent(collectorName)
        let destination = userDir.appendingPathComponent(collectorName).path
        let markerPath = userDir.appendingPathComponent(markerName).path
        guard fileManager.fileExists(atPath: source) else { return }
        if fileManager.fileExists(atPath: destination),
           let recorded = try? String(contentsOfFile: markerPath, encoding: .utf8)
               .trimmingCharacters(in: .whitespacesAndNewlines),
           !recorded.isEmpty,
           UpdateSecurity.isNewerVersion(recorded, than: bundledRelease) {
            return
        }
        try? fileManager.removeItem(atPath: destination)
        guard (try? fileManager.copyItem(atPath: source, toPath: destination)) != nil else { return }
        try? bundledRelease.write(toFile: markerPath, atomically: true, encoding: .utf8)
    }
}
