import AppKit
import CoreVideo
import QuartzCore
import SwiftUI

// 开发用：量面板滚动时每一帧主线程花了多久、掉了多少帧（不启动完整 App：不发心跳、不检查更新）。
//
//   Tokei --scroll-perf [--mode cards|dashboard|quota|news|settings|accounts] [--expand claude,codex]
//                       [--perf-seconds 6] [--perf-speed 1500] [--perf-hover] [--perf-flick]
//
//   --perf-hover  把光标挪到面板中间、面板接收鼠标（真实使用时鼠标就停在面板上，滚动时系统按光标位置做悬停命中检测）
//   --perf-flick  触控板「甩一下」：手指划 0.12 秒，松手后按系统的减速曲线惯性滑行，停一下再甩下一次
//
// 在主屏右上角按真实面板的样子开一个面板（同样的毛玻璃、皮肤背景层、圆角蒙版、真实数据和装好的 Tokei 的设置），
// 跟着屏幕刷新逐帧送「触控板滚动」事件，上下来回滚几趟，最后打印统计。
// 对照：环境变量 TOKEI_PERF_VARIANT（逗号分隔）关掉某一层再量一遍——
//   nomask     去掉内容层的圆角蒙版        noblur      藏掉系统毛玻璃
//   nobackdrop 藏掉皮肤背景动画层          noanim      背景层留着但不动
//   nohit      页面内容不参与命中检测（量按钮、悬停等交互区域每帧跟着滚动更新的开销上限）
//   nocardhover 卡片（Card）不挂悬停跟踪区域
// （2026-12-04 量过：这几层都不是滚动卡的原因，见 docs/incidents.md。）
enum ScrollPerf {
    private static let variants: Set<String> = PerfVariant.all
    private static var window: PanelWindow?
    private static var store: Store?
    private static var container: PanelContainerView?
    private static var host: NSView?
    private static var scroll: NSScrollView?
    private static var observers: [CFRunLoopObserver] = []
    private static var displayLink: CVDisplayLink?

    /// 主线程每一轮忙了多久（从被唤醒到再次睡下，包括 SwiftUI 刷新、排版和提交给系统画）。
    private static var loopStart: CFTimeInterval = 0
    private static var busy: [(start: CFTimeInterval, end: CFTimeInterval)] = []
    private static var measuring = false

    /// 跟屏幕刷新同步的节拍：上一拍的滚动主线程还没处理完，下一拍就到了，记一次掉帧。
    private static let lock = NSLock()
    private static var pending = false
    private static var vsyncs = 0
    private static var missed = 0
    private static var steps = 0
    private static var vsyncTimes: [CFTimeInterval] = []
    /// 这一拍的滚动已经在主线程上执行了（等这一轮排版、提交做完再放下一拍）。
    private static var stepRan = false

    private static var direction: CGFloat = -1   // 负数 = 往下滚（内容往上走）
    private static var began = false
    private static var startedAt: CFTimeInterval = 0
    private static var seconds: Double = 6
    private static var speed: Double = 1500       // 点 / 秒，平常触控板快速划动的速度
    private static var period: Double = 1.0 / 60
    private static var useEvents = true
    private static var lastOffset: CGFloat = -1
    private static var stuckSteps = 0
    private static var travelled: CGFloat = 0
    private static var hover = false
    private static var flick = false
    /// 甩动的状态：手指在划（剩余秒数）/ 惯性滑行（当前速度 点/秒）/ 停着（剩余秒数）。
    private enum Flick { case touch(Double), momentum(Double), rest(Double) }
    private static var flickState = Flick.rest(0)
    private static var flicks = 0

    static func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        MainActor.assumeIsolated { setup() }
        app.run()
        exit(0)
    }

    private static func arg(_ name: String) -> String? {
        guard let i = CommandLine.arguments.firstIndex(of: name), CommandLine.arguments.count > i + 1 else { return nil }
        return CommandLine.arguments[i + 1]
    }

    @MainActor
    private static func setup() {
        if let s = arg("--perf-seconds").flatMap(Double.init) { seconds = s }
        if let v = arg("--perf-speed").flatMap(Double.init) { speed = v }
        hover = CommandLine.arguments.contains("--perf-hover")
        flick = CommandLine.arguments.contains("--perf-flick")
        // swift build 出来的裸程序读的是另一份空设置：把装好的 Tokei 的设置挂上来（只读），皮肤、显示哪些工具、底栏样式都和真机一样。
        UserDefaults.standard.addSuite(named: "com.tokei.app")

        let store = Store(offline: false)
        store.primeCachedUsage()
        store.refreshSkin()
        guard let screen = NSScreen.main else { print("PERF ERROR no screen"); exit(3) }
        let vf = screen.visibleFrame
        let size = CGSize(width: Theme.panelWidth, height: PanelPlacement.maximumHeight(anchorVisibleFrame: vf))
        let layout = PanelLayoutContext(contentSize: size)
        let host = NSHostingView(rootView: PanelView(store: store, layout: layout))
        host.sizingOptions = []
        store.snapshotHost = host
        let win = PanelWindow()
        win.setContentSize(NSSize(width: size.width, height: size.height))
        let container = PanelContainerView(content: host, withBackdrop: true)
        win.contentView = container
        win.setFrameOrigin(NSPoint(x: vf.maxX - size.width - 8, y: vf.maxY - size.height))
        win.ignoresMouseEvents = !hover
        store.gate.setOpen(true)
        store.refreshTimestamp.setVisible(true)
        store.popoverVisible = true
        if let backdrop = container.backdrop {
            backdrop.isPanelVisible = true
            backdrop.skin = store.skin
            backdrop.animating = UserDefaults.standard.value(for: AppPreferences.panelBackdropMotion)
        }
        win.orderFrontRegardless()
        window = win
        self.store = store
        self.container = container
        self.host = host
        installObserver()
        let fps = screen.maximumFramesPerSecond
        print("PERF ENV macOS=\(ProcessInfo.processInfo.operatingSystemVersionString) screenMaxFPS=\(fps) scale=\(screen.backingScaleFactor)")
        print("PERF ENV skin=\(store.skin) liquid=\(Theme.liquid) mode=\(PanelView.initialMode) panel=\(Int(size.width))x\(Int(size.height)) variants=\(variants.sorted())")
        fflush(stdout)
        // 等数据、皮肤、预搭都落定再开始。
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { MainActor.assumeIsolated { begin() } }
    }

    @MainActor
    private static func applyVariants() {
        let v = variants
        if v.contains("nomask") { host?.layer?.mask = nil }
        if v.contains("noblur") {
            container?.subviews.filter { $0 is NSVisualEffectView }.forEach { $0.isHidden = true }
        }
        if v.contains("nobackdrop") {
            container?.backdrop?.animating = false
            container?.backdrop?.isHidden = true
        }
        if v.contains("noanim") { container?.backdrop?.animating = false }
    }

    private static func findScroll(in view: NSView) -> NSScrollView? {
        var best: NSScrollView?
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView, let doc = s.documentView, s.frame.width > 200, !s.isHiddenOrHasHiddenAncestor,
               doc.bounds.height > (best?.documentView?.bounds.height ?? 0) {
                best = s
            }
            v.subviews.forEach(walk)
        }
        walk(view)
        return best
    }

    @MainActor
    private static func begin() {
        applyVariants()
        guard let host else { exit(4) }
        let shown = PageShareImage.shownScroll.flatMap { $0.isDescendant(of: host) ? $0 : nil }
        // 只认正在显示的那页报上来的滚动区：藏在后面的常驻页只是透明、还在视图树里，按树找可能挑中看不见的那页。
        // 页面没报（比如项目页）才退回按树找最长的一个。
        guard let scroll = shown ?? (PageShareImage.shownScroll == nil ? findScroll(in: host) : nil), let doc = scroll.documentView else {
            print("PERF ERROR no scroll view"); fflush(stdout); exit(5)
        }
        self.scroll = scroll
        let viewport = scroll.contentView.bounds.height
        print("PERF PAGE content=\(Int(doc.bounds.height)) viewport=\(Int(viewport)) scrollable=\(Int(max(0, doc.bounds.height - viewport)))")
        guard doc.bounds.height - viewport > 40 else {
            print("PERF ERROR page too short to scroll (try --expand or another --mode)"); fflush(stdout); exit(6)
        }

        var link: CVDisplayLink?
        CVDisplayLinkCreateWithActiveCGDisplays(&link)
        guard let link else { print("PERF ERROR no display link"); exit(7) }
        // CVDisplayLink 在 ProMotion 屏上报的是 60Hz，按屏幕的最高刷新率算每帧预算（120Hz = 8.3ms）。
        let p = CVDisplayLinkGetActualOutputVideoRefreshPeriod(link)
        if p > 0 { period = p }
        if let fps = window?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond, fps > 0 {
            period = 1.0 / Double(fps)
        }
        if !hover, let main = NSScreen.screens.first {
            // 不放光标的组：先把光标挪到主屏左下角，免得上一次 --perf-hover 留在面板上，结果混进悬停的开销。
            CGWarpMouseCursorPosition(CGPoint(x: main.frame.minX + 40, y: main.frame.maxY - 40))
        }
        if hover, let win = window, let main = NSScreen.screens.first {
            // CGWarpMouseCursorPosition 用左上角为原点的全局坐标。
            let f = win.frame
            let point = CGPoint(x: f.midX, y: main.frame.maxY - f.midY)
            CGWarpMouseCursorPosition(point)
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
        print("PERF MODE hover=\(hover) flick=\(flick)")
        print("PERF RUN refresh=\(String(format: "%.1f", 1 / period))Hz speed=\(Int(speed))pt/s seconds=\(seconds) pid=\(getpid())")
        fflush(stdout)
        CVDisplayLinkSetOutputHandler(link) { _, _, _, _, _ in
            let t = CACurrentMediaTime()
            lock.lock()
            vsyncs += 1
            vsyncTimes.append(t)
            let busyNow = pending
            if busyNow { missed += 1 } else { pending = true }
            lock.unlock()
            if !busyNow {
                DispatchQueue.main.async { MainActor.assumeIsolated { step() } }
            }
            return kCVReturnSuccess
        }
        displayLink = link
        startedAt = CACurrentMediaTime()
        busy.removeAll()
        measuring = true
        CVDisplayLinkStart(link)
    }

    private static func offset(_ s: NSScrollView) -> CGFloat {
        guard let doc = s.documentView else { return 0 }
        let visible = s.contentView.bounds
        return doc.isFlipped ? visible.minY : doc.bounds.height - visible.maxY
    }

    @MainActor
    private static func step() {
        lock.lock(); stepRan = true; lock.unlock()
        guard measuring, let scroll, let doc = scroll.documentView else { return }
        steps += 1
        if lastOffset >= 0 { travelled += abs(offset(scroll) - lastOffset) }
        let maxOffset = max(0, doc.bounds.height - scroll.contentView.bounds.height)
        let now = offset(scroll)
        if direction < 0 && now >= maxOffset - 4 { direction = 1 }
        if direction > 0 && now <= 4 { direction = -1 }
        if flick, useEvents {
            flickStep(scroll)
            lastOffset = offset(scroll)
            if CACurrentMediaTime() - startedAt >= seconds { finish() }
            return
        }
        let dy = direction * CGFloat(speed * period)
        if useEvents, let event = wheelEvent(dy: dy, phase: began ? 2 : 1) {
            began = true
            scroll.scrollWheel(with: event)
        } else {
            let target = min(maxOffset, max(0, now - dy))
            let visible = scroll.contentView.bounds
            let y = doc.isFlipped ? target : doc.bounds.height - visible.height - target
            scroll.contentView.scroll(to: NSPoint(x: visible.minX, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        let after = offset(scroll)
        // 事件送进去却没动（系统没认这种合成事件）：改成直接挪滚动位置。
        if useEvents {
            stuckSteps = abs(after - lastOffset) < 0.1 ? stuckSteps + 1 : 0
            if stuckSteps >= 6 {
                useEvents = false
                print("PERF NOTE synthetic wheel events ignored, falling back to direct clip-view scrolling"); fflush(stdout)
            }
        }
        lastOffset = after
        if CACurrentMediaTime() - startedAt >= seconds { finish() }
    }

    /// 甩一下：手指划 0.12 秒（滚动阶段 began → changed → ended），松手后惯性滑行
    /// （惯性阶段 began → continue → end，速度按系统常用的每毫秒 ×0.998 衰减），停 0.25 秒再甩下一次。
    @MainActor
    private static func flickStep(_ scroll: NSScrollView) {
        func send(_ dy: Double, phase: Int64, momentum: Int64) {
            if let e = wheelEvent(dy: CGFloat(dy), phase: phase, momentum: momentum) { scroll.scrollWheel(with: e) }
        }
        switch flickState {
        case .rest(let left):
            if left > period { flickState = .rest(left - period); return }
            if let doc = scroll.documentView {
                let maxOffset = max(0, doc.bounds.height - scroll.contentView.bounds.height)
                let now = offset(scroll)
                if now >= maxOffset * 0.6 { direction = 1 } else if now <= maxOffset * 0.4 { direction = -1 }
            }
            flicks += 1
            send(Double(direction) * speed * period, phase: 1, momentum: 0)
            flickState = .touch(0.12 - period)
        case .touch(let left):
            if left > 0 {
                send(Double(direction) * speed * period, phase: 2, momentum: 0)
                flickState = .touch(left - period)
            } else {
                send(0, phase: 4, momentum: 0)
                send(Double(direction) * speed * period, phase: 0, momentum: 1)
                flickState = .momentum(speed)
            }
        case .momentum(let v):
            let next = v * pow(0.998, period * 1000)
            if next < 20 {
                send(0, phase: 0, momentum: 3)
                flickState = .rest(0.25)
            } else {
                send(Double(direction) * next * period, phase: 0, momentum: 2)
                flickState = .momentum(next)
            }
        }
    }

    /// 和触控板一样的连续滚动事件（像素单位、带滚动阶段）。
    private static func wheelEvent(dy: CGFloat, phase: Int64, momentum: Int64 = 0) -> NSEvent? {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                               wheel1: Int32(dy.rounded()), wheel2: 0, wheel3: 0) else { return nil }
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: Double(dy))
        cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(dy))
        return NSEvent(cgEvent: cg)
    }

    private static func installObserver() {
        let rl = CFRunLoopGetMain()
        let a = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, CFIndex.min) { _, _ in
            loopStart = CACurrentMediaTime()
        }
        let b = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { _, _ in
            let now = CACurrentMediaTime()
            if measuring, loopStart > 0 { busy.append((loopStart, now)) }
            loopStart = 0
            // 这一拍的滚动连同排版、提交都做完了，可以接下一拍。
            lock.lock()
            if stepRan { pending = false; stepRan = false }
            lock.unlock()
        }
        CFRunLoopAddObserver(rl, a, .commonModes)
        CFRunLoopAddObserver(rl, b, .commonModes)
        observers = [a!, b!]
    }

    @MainActor
    private static func finish() {
        measuring = false
        if let displayLink { CVDisplayLinkStop(displayLink) }
        let elapsed = CACurrentMediaTime() - startedAt
        let ms = busy.map { ($0.end - $0.start) * 1000 }.sorted()
        func pct(_ q: Double) -> Double { ms.isEmpty ? 0 : ms[min(ms.count - 1, Int(Double(ms.count - 1) * q))] }
        let budget = period * 1000
        let total = ms.reduce(0, +)
        let f = { (v: Double) in String(format: "%.1f", v) }
        lock.lock(); let v = vsyncs, m = missed; lock.unlock()
        if flick { print("PERF RESULT flicks=\(flicks)") }
        print("PERF RESULT frames(vsync)=\(v) handled=\(steps) missed=\(m) missedPct=\(f(v > 0 ? Double(m) / Double(v) * 100 : 0))% effectiveFPS=\(f(Double(steps) / elapsed)) travelled=\(Int(travelled))pt events=\(useEvents)")
        print("PERF RESULT mainThreadMs p50=\(f(pct(0.5))) p90=\(f(pct(0.9))) p99=\(f(pct(0.99))) max=\(f(ms.last ?? 0)) budget=\(f(budget)) overBudget=\(ms.filter { $0 > budget }.count) over16ms=\(ms.filter { $0 > 16.7 }.count) over33ms=\(ms.filter { $0 > 33.4 }.count) busyPct=\(f(total / (elapsed * 1000) * 100))%")
        // 按屏幕节拍分桶：每一拍里主线程一共忙了多久（一次滚动的活可能拆在好几轮里做完）。
        lock.lock(); let times = vsyncTimes; lock.unlock()
        var perFrame: [Double] = []
        if times.count > 1 {
            var j = 0
            for i in 0..<(times.count - 1) {
                let a = times[i], b = times[i + 1]
                while j < busy.count && busy[j].end <= a { j += 1 }
                var sum = 0.0, k = j
                while k < busy.count && busy[k].start < b {
                    sum += min(b, busy[k].end) - max(a, busy[k].start)
                    k += 1
                }
                perFrame.append(sum * 1000)
            }
        }
        let pf = perFrame.sorted()
        func q(_ x: Double) -> Double { pf.isEmpty ? 0 : pf[min(pf.count - 1, Int(Double(pf.count - 1) * x))] }
        print("PERF RESULT perVsyncBusyMs p50=\(f(q(0.5))) p90=\(f(q(0.9))) p99=\(f(q(0.99))) max=\(f(pf.last ?? 0)) over70pctBudget=\(pf.filter { $0 > budget * 0.7 }.count) overBudget=\(pf.filter { $0 > budget }.count)")
        fflush(stdout)
        exit(0)
    }
}
