import Foundation

// 外接显示器亮度的纯逻辑：DDC/CI 数据包怎么拼、显示器的回包怎么读、百分比怎么换算、档位怎么匹配。
// 不碰任何系统接口（那些在 MonitorBrightness.swift），所以能单独编译检查（tests/swift/BrightnessLogicCheck.swift）。
//
// DDC/CI 是电脑通过视频线给显示器发指令的标准：这里只用到「亮度」这一个指令（VCP 0x10）。

public enum BrightnessLogic {
    /// 面板里的固定档位（弹层下面一排，一键切换）。
    public static let presets = [0, 25, 50, 75, 100]

    public static let vcpBrightness: UInt8 = 0x10
    /// 显示器自带扬声器的音量（你的 Dell 实测支持）。
    public static let vcpVolume: UInt8 = 0x62
    /// 显示器的 DDC 从机地址（7 位 0x37，线上写成 0x6E）和数据偏移。
    public static let chipAddress: UInt32 = 0x37
    public static let dataAddress: UInt32 = 0x51

    /// 校验字节：从机地址（左移一位）、数据偏移和包内所有字节依次异或。
    public static func checksum(_ body: [UInt8]) -> UInt8 {
        body.reduce(UInt8(chipAddress << 1) ^ UInt8(dataAddress)) { $0 ^ $1 }
    }

    /// 「设置亮度」包：0x84 0x03 <指令> <值高字节> <值低字节> <校验>。
    public static func writePacket(vcp: UInt8 = vcpBrightness, value: Int) -> [UInt8] {
        let v = UInt16(clamping: max(0, value))
        var body: [UInt8] = [0x84, 0x03, vcp, UInt8(v >> 8), UInt8(v & 0xFF)]
        body.append(checksum(body))
        return body
    }

    /// 「读取亮度」请求包：0x82 0x01 <指令> <校验>。
    public static func readRequest(vcp: UInt8 = vcpBrightness) -> [UInt8] {
        var body: [UInt8] = [0x82, 0x01, vcp]
        body.append(checksum(body))
        return body
    }

    /// 解析显示器的回包（至少 10 字节）：最大值在第 6、7 字节，当前值在第 8、9 字节（高字节在前）。
    /// 最大值为 0、当前值超过最大值、或者包太短都当作读取失败。
    public static func parseReply(_ bytes: [UInt8]) -> (current: Int, max: Int)? {
        guard bytes.count >= 10 else { return nil }
        let maximum = Int(bytes[6]) << 8 | Int(bytes[7])
        let current = Int(bytes[8]) << 8 | Int(bytes[9])
        guard maximum > 0, current <= maximum else { return nil }
        return (current, maximum)
    }

    /// 显示器原始值 → 0–100 的百分比。
    public static func percent(raw: Int, max: Int) -> Int {
        guard max > 0 else { return 0 }
        return clampPercent(Int((Double(raw) * 100 / Double(max)).rounded()))
    }

    /// 0–100 的百分比 → 显示器原始值（多数显示器最大值就是 100，少数不是）。
    public static func raw(percent: Int, max: Int) -> Int {
        Int((Double(clampPercent(percent)) * Double(max) / 100).rounded())
    }

    public static func clampPercent(_ p: Int) -> Int { Swift.min(100, Swift.max(0, p)) }

    /// 当前亮度正好落在哪个固定档位上（差 1 以内算命中，因为有的显示器最大值不是 100，换算会差 1）；
    /// 不在任何档位上时返回 nil，弹层里就不高亮档位。
    public static func matchingPreset(_ percent: Int) -> Int? {
        presets.firstIndex { abs($0 - percent) <= 1 }
    }

    /// 拖动胶囊时：横向位置 → 百分比。
    public static func percent(atX x: Double, width: Double) -> Int {
        guard width > 0 else { return 0 }
        return clampPercent(Int((x / width * 100).rounded()))
    }

    // MARK: 键盘控制

    /// 键盘上能被接管的四个键。
    public enum MonitorKey: Equatable {
        case brightnessUp, brightnessDown, volumeUp, volumeDown

        public var isBrightness: Bool { self == .brightnessUp || self == .brightnessDown }
        public var isUp: Bool { self == .brightnessUp || self == .volumeUp }
    }

    /// 每按一下调多少（百分比）。
    public static let keyStep = 5

    /// 媒体键事件（NX_SYSDEFINED，子类型 8）里的按键编号：0 音量加、1 音量减、2 亮度加、3 亮度减。
    public static func monitorKey(systemKeyCode code: Int) -> MonitorKey? {
        switch code {
        case 0: return .volumeUp
        case 1: return .volumeDown
        case 2: return .brightnessUp
        case 3: return .brightnessDown
        default: return nil
        }
    }

    /// 苹果键盘上的亮度键有时作为普通按键事件到达：虚拟键码 144 亮度加、145 亮度减。
    public static func monitorKey(keyboardKeyCode code: Int) -> MonitorKey? {
        switch code {
        case 144: return .brightnessUp
        case 145: return .brightnessDown
        default: return nil
        }
    }

    /// 按一下键之后的新百分比：先对齐到步长的整倍数（25 按加是 30，不是 30 以外的怪数），再走一步。
    public static func stepped(_ percent: Int, up: Bool, step: Int = keyStep) -> Int {
        guard step > 0 else { return clampPercent(percent) }
        let p = clampPercent(percent)
        if up { return clampPercent((p / step + 1) * step) }
        return clampPercent(((p + step - 1) / step - 1) * step)
    }
}
