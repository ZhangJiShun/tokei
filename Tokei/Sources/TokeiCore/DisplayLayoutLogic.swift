import Foundation

// 切换主显示器的纯逻辑：macOS 里「主显示器」就是坐标原点 (0,0) 所在的那块屏。
// 把选中的屏挪到原点，其余屏整体平移同样的距离，各屏之间的相对位置（谁在谁左边）不变。
// 不碰系统接口（那些在 MainDisplay.swift），所以能单独编译检查（tests/swift/DisplayLayoutCheck.swift）。

public struct DisplayFrame: Equatable {
    public var id: UInt32
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(id: UInt32, x: Int, y: Int, width: Int, height: Int) {
        self.id = id
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public enum DisplayLayoutLogic {
    /// 把 `newMain` 设为主屏后，每块屏应该放在哪个坐标。找不到该屏时返回 nil（不改任何东西）。
    public static func origins(settingMain newMain: UInt32, in frames: [DisplayFrame]) -> [UInt32: (x: Int, y: Int)]? {
        guard let target = frames.first(where: { $0.id == newMain }) else { return nil }
        var result: [UInt32: (x: Int, y: Int)] = [:]
        for f in frames { result[f.id] = (f.x - target.x, f.y - target.y) }
        return result
    }

    /// 当前的主屏：坐标在原点的那块。
    public static func mainID(in frames: [DisplayFrame]) -> UInt32? {
        frames.first { $0.x == 0 && $0.y == 0 }?.id
    }
}
