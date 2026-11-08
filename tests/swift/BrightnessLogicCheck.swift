import Foundation

// 亮度纯逻辑的检查：数据包字节、校验、回包解析、百分比换算、档位匹配。不碰硬件。
@main
struct BrightnessLogicCheck {
    static var failures: [String] = []
    static func check(_ ok: Bool, _ msg: String) { if !ok { failures.append(msg); print("FAIL " + msg) } }

    static func main() {
        // 校验：0x37<<1 = 0x6E，再与 0x51 和包内字节依次异或。
        // 手算：设置亮度 80 → 6E^51 = 3F；3F^84=BB；BB^03=B8；B8^10=A8；A8^00=A8；A8^50=F8
        let w = BrightnessLogic.writePacket(value: 80)
        check(w == [0x84, 0x03, 0x10, 0x00, 0x50, 0xF8], "写包 80 应为 84 03 10 00 50 F8，实际 \(w.map { String(format: "%02X", $0) })")
        // 值超过一个字节：300 = 0x012C
        let w2 = BrightnessLogic.writePacket(value: 300)
        check(w2[3] == 0x01 && w2[4] == 0x2C, "300 应拆成高 01 低 2C")
        check(BrightnessLogic.writePacket(value: -5)[4] == 0, "负数当 0")
        // 读请求：3F^82=BD；BD^01=BC；BC^10=AC
        check(BrightnessLogic.readRequest() == [0x82, 0x01, 0x10, 0xAC], "读请求应为 82 01 10 AC")

        // 回包：最大 100（0x0064），当前 80（0x0050）
        let reply: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x10, 0x00, 0x00, 0x64, 0x00, 0x50, 0x00, 0x00]
        let p = BrightnessLogic.parseReply(reply)
        check(p?.current == 80 && p?.max == 100, "回包应读出 80 / 100")
        check(BrightnessLogic.parseReply([0x6E, 0x88]) == nil, "太短的回包是失败")
        var zero = reply; zero[7] = 0
        check(BrightnessLogic.parseReply(zero) == nil, "最大值为 0 是失败")
        var over = reply; over[9] = 0x70
        check(BrightnessLogic.parseReply(over) == nil, "当前值超过最大值是失败")

        // 换算
        check(BrightnessLogic.percent(raw: 80, max: 100) == 80, "80/100 = 80%")
        check(BrightnessLogic.percent(raw: 40, max: 255) == 16, "40/255 ≈ 16%")
        check(BrightnessLogic.percent(raw: 5, max: 0) == 0, "最大值 0 不崩")
        check(BrightnessLogic.raw(percent: 50, max: 255) == 128, "50% of 255 ≈ 128")
        check(BrightnessLogic.raw(percent: 150, max: 100) == 100, "超过 100% 按 100 算")
        check(BrightnessLogic.raw(percent: -3, max: 100) == 0, "负数按 0 算")

        // 档位
        check(BrightnessLogic.presets == [0, 25, 50, 75, 100], "档位是 0/25/50/75/100")
        check(BrightnessLogic.matchingPreset(50) == 2, "50 命中第 3 档")
        check(BrightnessLogic.matchingPreset(49) == 2, "差 1 以内算命中")
        check(BrightnessLogic.matchingPreset(60) == nil, "60 不在任何档位上")
        check(BrightnessLogic.matchingPreset(0) == 0 && BrightnessLogic.matchingPreset(100) == 4, "两端命中")

        // 拖动位置
        check(BrightnessLogic.percent(atX: 95, width: 190) == 50, "一半位置是 50%")
        check(BrightnessLogic.percent(atX: -20, width: 190) == 0, "左边拖出去是 0")
        check(BrightnessLogic.percent(atX: 400, width: 190) == 100, "右边拖出去是 100")
        check(BrightnessLogic.percent(atX: 10, width: 0) == 0, "宽度 0 不崩")

        if failures.isEmpty { print("brightness logic checks passed") } else { exit(1) }
    }
}
