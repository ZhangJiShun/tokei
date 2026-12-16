import Foundation

/// DeepSeek Harness 解压副本目录（~/.tokei/cache/dsh-sessions）的清理。
public enum DeepSeekCacheSweep {
    /// 每天一次：清掉解压目录里不在清单上的陈旧 .jsonl（中断的解压、改过名的会话；放满 14 天才删）
    /// 和放了一天以上的空目录。清单本身和清单上的副本不动。
    public static func run(root: URL, keep: Set<String>, now: Date) {
        let fm = FileManager.default
        let rootPath = root.standardizedFileURL.path
        let prefix = rootPath + "/"
        guard let enumerator = fm.enumerator(atPath: rootPath) else { return }
        var directories: [String] = []
        for case let relative as String in enumerator {
            let path = prefix + relative
            guard let attributes = try? fm.attributesOfItem(atPath: path),
                  let modified = attributes[.modificationDate] as? Date else { continue }
            let age = now.timeIntervalSince(modified)
            if attributes[.type] as? FileAttributeType == .typeDirectory {
                if age >= 24 * 3600 { directories.append(path) }
                continue
            }
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  relative.hasSuffix(".jsonl"), !keep.contains(relative),
                  age >= 14 * 24 * 3600 else { continue }
            try? fm.removeItem(atPath: path)
        }
        // 深的先删；非空目录删不掉（rmdir 语义），正好
        for path in directories.sorted(by: { $0.count > $1.count }) {
            _ = rmdir(path)
        }
    }
}
