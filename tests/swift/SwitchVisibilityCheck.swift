import AppKit
import SwiftUI

private func check(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
    if !condition() {
        fputs("FAIL line \(line): \(message)\n", stderr)
        exit(1)
    }
}

@MainActor
private func spin(_ seconds: TimeInterval) {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

/// 将 NSHostingView 截图重绘进固定 8bpc sRGB premultipliedLast 位图再统计主色像素，避免外接屏 EDR 16bpc float 或 BGRA 字节序差异。
@MainActor
private func dominantColorCounts(in view: NSView) -> (red: Int, green: Int, blue: Int) {
    view.layoutSubtreeIfNeeded()
    let bounds = view.bounds
    guard bounds.width > 0, bounds.height > 0,
          let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else {
        return (0, 0, 0)
    }
    view.cacheDisplay(in: bounds, to: rep)
    guard let cg = rep.cgImage else { return (0, 0, 0) }
    let w = cg.width, h = cg.height
    guard w > 0, h > 0,
          let cs = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
              data: nil,
              width: w,
              height: h,
              bitsPerComponent: 8,
              bytesPerRow: w * 4,
              space: cs,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
          ),
          let raw = ctx.data else {
        return (0, 0, 0)
    }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    let ptr = raw.assumingMemoryBound(to: UInt8.self)
    var red = 0, green = 0, blue = 0
    for y in stride(from: 0, to: h, by: 2) {
        for x in stride(from: 0, to: w, by: 2) {
            let idx = (y * w + x) * 4
            let r = Int(ptr[idx]), g = Int(ptr[idx + 1]), b = Int(ptr[idx + 2]), a = Int(ptr[idx + 3])
            guard a > 180 else { continue }
            if r > 180 && g < 80 && b < 80 { red += 1 }
            else if g > 180 && r < 80 && b < 80 { green += 1 }
            else if b > 180 && r < 80 && g < 80 { blue += 1 }
        }
    }
    return (red, green, blue)
}

@MainActor
private final class TwoStepPageModel: ObservableObject {
    @Published var mode: Int = 0
    @Published var incoming: Int? = nil

    var slots: [Int] {
        guard let incoming, incoming != mode else { return [mode] }
        return [mode, incoming]
    }

    func go(to next: Int) {
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) {
            incoming = next
        }
        Motion.afterCommit { [weak self] in
            guard let self, self.incoming == next else { return }
            withAnimation(Motion.pageReveal) {
                self.mode = next
                self.incoming = nil
            }
        }
    }
}

private struct TwoStepPageHost: View {
    @ObservedObject var model: TwoStepPageModel

    var body: some View {
        ZStack(alignment: .top) {
            Color.black
            ForEach(model.slots, id: \.self) { m in
                let shown = m == model.mode
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(m == 0 ? Color(red: 1, green: 0, blue: 0) : Color(red: 0, green: 1, blue: 0))
                            .frame(width: 240, height: 120)
                            .staggerIn(0)
                    }
                    .padding(16)
                }
                .opacity(shown ? 1 : 0)
                .allowsHitTesting(shown)
                .environment(\.tokeiPageActive, shown)
                .transition(Motion.pageTransition)
            }
        }
        .frame(width: 280, height: 220)
    }
}

@MainActor
private final class KeepAliveModel: ObservableObject {
    @Published var tab: Int = 0
    let trim = PanelTrimModel()
}

private struct KeepAliveHost: View {
    @ObservedObject var model: KeepAliveModel

    var body: some View {
        ZStack(alignment: .top) {
            Color.black
            KeepAliveSwitch(selection: model.tab, ids: [0, 1], trimModel: model.trim) { id in
                VStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(id == 0 ? Color(red: 1, green: 0, blue: 0) : Color(red: 0, green: 0, blue: 1))
                        .frame(width: 240, height: 120)
                        .staggerIn(0)
                }
                .padding(16)
            }
        }
        .frame(width: 280, height: 220)
    }
}

@MainActor
private final class FXProbeModel: ObservableObject {
    @Published var trigger: String = "0|true"
    @Published var enabled: Bool = false
    var maxGlow: Double = 0
    var maxLensWidth: CGFloat = 1
}

private struct FXProbeHost: View {
    @ObservedObject var model: FXProbeModel

    var body: some View {
        LiquidFXTimeline(trigger: model.trigger, enabled: model.enabled) { fx in
            let _ = {
                if fx.glow > model.maxGlow { model.maxGlow = fx.glow }
                if fx.lensScale.width > model.maxLensWidth { model.maxLensWidth = fx.lensScale.width }
            }()
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.purple)
                .frame(width: 80 * fx.lensScale.width, height: 32)
        }
        .frame(width: 160, height: 60)
    }
}

@main
struct SwitchVisibilityCheck {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        RenderMode.offscreen = false

        let window = NSPanel(
            contentRect: NSRect(x: 80, y: 80, width: 280, height: 220),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.alphaValue = 0.01
        window.isReleasedWhenClosed = false

        // 1. 整页两步切换（go(to:)：先在后台 tokeiPageActive=false 搭好，下一轮再切到 true）后卡片必须浮现可见
        let pageModel = TwoStepPageModel()
        let pageHost = NSHostingView(rootView: TwoStepPageHost(model: pageModel))
        pageHost.frame = NSRect(x: 0, y: 0, width: 280, height: 220)
        window.contentView = pageHost
        window.orderFrontRegardless()
        spin(0.55)
        let initialCounts = dominantColorCounts(in: pageHost)
        check(initialCounts.red > 500, "首次打开总览卡片应渲染出红色块（实际 red=\(initialCounts.red)）")

        pageModel.go(to: 1)
        spin(0.65)
        let page1Counts = dominantColorCounts(in: pageHost)
        check(page1Counts.green > 500, "切到新页后 StaggerIn 卡片不能卡在透明 0（实际 green=\(page1Counts.green)）")

        pageModel.go(to: 0)
        spin(0.65)
        let page0BackCounts = dominantColorCounts(in: pageHost)
        check(page0BackCounts.red > 500, "切回原页后 StaggerIn 卡片不能卡在透明 0（实际 red=\(page0BackCounts.red)）")

        // 2. 页内切换（KeepAliveSwitch：统计的额度|用量、资讯的热点|日报）切到未访问子页后卡片必须浮现可见
        let keepModel = KeepAliveModel()
        let keepHost = NSHostingView(rootView: KeepAliveHost(model: keepModel))
        keepHost.frame = NSRect(x: 0, y: 0, width: 280, height: 220)
        window.contentView = keepHost
        spin(0.55)
        check(dominantColorCounts(in: keepHost).red > 500, "KeepAliveSwitch 初始子页卡片应可见")

        keepModel.tab = 1
        spin(0.65)
        let sub1Counts = dominantColorCounts(in: keepHost)
        check(sub1Counts.blue > 500, "KeepAliveSwitch 切到第二子页后卡片不能卡在透明 0（实际 blue=\(sub1Counts.blue)）")

        // 3. LiquidFXTimeline：仅 enabled 恢复（如松开拖动）不误播；trigger 与 enabled 同帧变真时正常起播
        if !Motion.reduced {
            let fxModel = FXProbeModel()
            let fxHost = NSHostingView(rootView: FXProbeHost(model: fxModel))
            fxHost.frame = NSRect(x: 0, y: 0, width: 160, height: 60)
            window.contentView = fxHost
            spin(0.08)
            fxModel.enabled = true
            spin(0.12)
            check(fxModel.maxGlow == 0, "仅 enabled 从 false 恢复为 true、trigger 未变时不应误播动效（maxGlow=\(fxModel.maxGlow)）")

            fxModel.enabled = false
            spin(0.05)
            fxModel.trigger = "1|true"
            fxModel.enabled = true
            spin(0.25)
            check(fxModel.maxGlow > 0.1 && fxModel.maxLensWidth > 1.05,
                  "LiquidFXTimeline 在 awaiting 结束与 fxTrigger 递增同帧发生时不能漏播动效（maxGlow=\(fxModel.maxGlow), maxLensWidth=\(fxModel.maxLensWidth)）")
        }

        window.orderOut(nil)
        print("OK")
    }
}
