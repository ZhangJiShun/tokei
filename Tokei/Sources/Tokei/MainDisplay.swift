import AppKit
import CoreGraphics

// 一键切换主显示器：把选中的屏挪到坐标原点，效果等同于在「系统设置 → 显示器」里把菜单栏拖到另一块屏。
// 只用系统公开的显示器配置接口（CGConfigureDisplayOrigin），不改分辨率和刷新率，不需要额外权限。
// 切换会让菜单栏和程序坞跳到所选屏幕；设置是永久的（和在系统设置里改一样，重启后仍生效）。

struct DisplayItem: Identifiable, Equatable {
    var id: UInt32
    var name: String
    var isMain: Bool
    var isBuiltin: Bool
}

final class MainDisplay: ObservableObject {
    static let shared = MainDisplay()

    @Published private(set) var items: [DisplayItem] = []
    /// 只有 2 块及以上的屏幕才有「切换主屏」可做。
    var available: Bool { items.count >= 2 }

    /// 离屏截图 / 演示：`TOKEI_BRIGHTNESS_DEMO=1` 或离屏模式下用假数据，不碰系统。
    private static var demo: Bool {
        ProcessInfo.processInfo.environment["TOKEI_BRIGHTNESS_DEMO"] == "1" || RenderMode.offscreen
    }

    private init() {
        refresh()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.refresh() }
    }

    func refresh() {
        if Self.demo {
            items = [DisplayItem(id: 5, name: "DELL S2725QS", isMain: true, isBuiltin: false),
                     DisplayItem(id: 1, name: L("内建显示器"), isMain: false, isBuiltin: true)]
            return
        }
        let ids = Self.activeIDs()
        let names = Self.screenNames()
        let next = ids.map { id in
            DisplayItem(id: id, name: names[id] ?? L("显示器"),
                        isMain: CGDisplayIsMain(id) != 0, isBuiltin: CGDisplayIsBuiltin(id) != 0)
        }
        if next != items { items = next }
    }

    /// 设为主显示器。成功返回 true；失败时什么都没改。
    @discardableResult
    func setMain(_ id: UInt32) -> Bool {
        if Self.demo {
            items = items.map { var i = $0; i.isMain = ($0.id == id); return i }
            return true
        }
        let frames = Self.activeIDs().map { d -> DisplayFrame in
            let b = CGDisplayBounds(d)
            return DisplayFrame(id: d, x: Int(b.origin.x), y: Int(b.origin.y), width: Int(b.width), height: Int(b.height))
        }
        guard let origins = DisplayLayoutLogic.origins(settingMain: id, in: frames) else { return false }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        for (d, o) in origins {
            if CGConfigureDisplayOrigin(config, d, Int32(o.x), Int32(o.y)) != .success {
                CGCancelDisplayConfiguration(config)
                return false
            }
        }
        let ok = CGCompleteDisplayConfiguration(config, .permanently) == .success
        // Complete 无论成败都已结束这次配置,失败后不能再 Cancel。
        refresh()
        return ok
    }

    /// 两块屏时，主屏和另一块互换（页眉的一键图标）。
    func swap() {
        guard items.count == 2, let other = items.first(where: { !$0.isMain }) else { return }
        setMain(other.id)
    }

    private static func activeIDs() -> [UInt32] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &n) == .success else { return [] }
        return Array(ids.prefix(Int(n)))
    }

    private static func screenNames() -> [UInt32: String] {
        var out: [UInt32: String] = [:]
        for s in NSScreen.screens {
            if let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                out[id] = s.localizedName
            }
        }
        return out
    }
}
