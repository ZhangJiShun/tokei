import AppKit
import QuartzCore
import CoreImage

// 七曜场景（2026-11-08 定稿效果图 tokei-redesign-七曜真实感-v12.html）用到的公共工具：
//   · 噪声纹理（云、焦散、水面波纹）：分形柏林噪声算一次、按参数缓存成图片，运行时只平移 / 淡入淡出；
//   · 预先画好再模糊的图（光束、柔光斑、前景虚化的叶子）：CIGaussianBlur 只跑一次；
//   · 不规则闪动的关键帧表（星星闪、火光跳、灯笼明暗）。
// 都在搭场景时一次做完，Tokei 不逐帧干活；动画仍全部交给 Core Animation。

/// 经典柏林噪声（梯度噪声）。种子固定，同一组参数每次生成的纹理都一样。
struct PerlinNoise {
    private var p: [Int]

    init(seed: Int) {
        var perm = Array(0..<256)
        var s = UInt64(truncatingIfNeeded: seed) &* 0x9E37_79B9_7F4A_7C15 &+ 1
        for i in stride(from: 255, to: 0, by: -1) {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            let j = Int((s >> 33) % UInt64(i + 1))
            perm.swapAt(i, j)
        }
        p = perm + perm
    }

    private func fade(_ t: Double) -> Double { t * t * t * (t * (t * 6 - 15) + 10) }

    private func grad(_ h: Int, _ x: Double, _ y: Double) -> Double {
        switch h & 7 {
        case 0: return x + y
        case 1: return -x + y
        case 2: return x - y
        case 3: return -x - y
        case 4: return x
        case 5: return -x
        case 6: return y
        default: return -y
        }
    }

    /// 约 -1…1。
    func noise(_ x: Double, _ y: Double) -> Double {
        let xf = floor(x), yf = floor(y)
        let xi = Int(xf) & 255, yi = Int(yf) & 255
        let dx = x - xf, dy = y - yf
        let u = fade(dx), v = fade(dy)
        let aa = p[p[xi] + yi], ab = p[p[xi] + yi + 1], ba = p[p[xi + 1] + yi], bb = p[p[xi + 1] + yi + 1]
        let x1 = grad(aa, dx, dy) + u * (grad(ba, dx - 1, dy) - grad(aa, dx, dy))
        let x2 = grad(ab, dx, dy - 1) + u * (grad(bb, dx - 1, dy - 1) - grad(ab, dx, dy - 1))
        return x1 + v * (x2 - x1)
    }
}

enum SkinTexture {
    private static var cache: [String: CGImage] = [:]
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// 噪声纹理：每个像素算分形噪声 n，透明度 = clamp(amul × n + aadd)，颜色固定。
    /// 和效果图的 SVG feTurbulence + feColorMatrix 同一个思路：
    ///   · fractal（云、雾）：n = (Σ 噪声 × 振幅 + 1) / 2，平均约 0.5；
    ///   · turbulence（焦散光网）：n = Σ |噪声| × 振幅，过零处接近 0 —— 用负的 amul 把那些细线变亮。
    /// fx / fy：每个设计点的频率（同 SVG baseFrequency）；scale：每个设计点几个像素；vignette > 0 时边缘椭圆形淡出。
    static func noise(width: Int, height: Int, fx: Double, fy: Double, octaves: Int, seed: Int,
                      color: SkinRGB, amul: Double, aadd: Double, turbulence: Bool = false,
                      scale: Double = 1, blur: Double = 0, vignette: Double = 0) -> CGImage? {
        let key = "n|\(width)|\(height)|\(fx)|\(fy)|\(octaves)|\(seed)|\(color.r),\(color.g),\(color.b)|\(amul)|\(aadd)|\(turbulence)|\(scale)|\(blur)|\(vignette)"
        if let hit = cache[key] { return hit }
        let pw = max(1, Int(Double(width) * scale)), ph = max(1, Int(Double(height) * scale))
        let perlin = PerlinNoise(seed: seed)
        var data = [UInt8](repeating: 0, count: pw * ph * 4)
        let cr = color.r / 255, cg = color.g / 255, cb = color.b / 255
        for py in 0..<ph {
            let y = Double(py) / scale
            for px in 0..<pw {
                let x = Double(px) / scale
                var sum = 0.0, amp = 1.0, f = 1.0
                for _ in 0..<octaves {
                    let n = perlin.noise(x * fx * f, y * fy * f)
                    sum += (turbulence ? abs(n) : n) * amp
                    amp *= 0.5; f *= 2
                }
                let v = turbulence ? sum : (sum + 1) / 2
                var a = min(1, max(0, amul * v + aadd))
                if vignette > 0 {
                    // 椭圆形淡出：距中心 vignette 以内不变，往外线性淡到边缘透明（云、雾的轮廓，不用图层遮罩）
                    let ex = (x - Double(width) / 2) / (Double(width) / 2), ey = (y - Double(height) / 2) / (Double(height) / 2)
                    let d = (ex * ex + ey * ey).squareRoot()
                    if d > vignette { a *= max(0, 1 - (d - vignette) / (1 - vignette)) }
                }
                let i = (py * pw + px) * 4
                // 预乘透明度
                data[i] = UInt8(cr * a * 255); data[i + 1] = UInt8(cg * a * 255); data[i + 2] = UInt8(cb * a * 255); data[i + 3] = UInt8(a * 255)
            }
        }
        guard let provider = CGDataProvider(data: Data(data) as CFData),
              var image = CGImage(width: pw, height: ph, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: pw * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        if blur > 0, let b = blurred(image, radius: blur * scale) { image = b }
        if cache.count > 80 { cache.removeAll() }
        cache[key] = image
        return image
    }

    /// 在一张透明画布上按设计坐标（y 向下、单位 = 设计点）画图，可选整体高斯模糊。
    /// pad：四周多留的边（模糊会往外扩），画布原点仍是 (0, 0)，返回的图比 size 大 2×pad。
    static func draw(key: String?, size: CGSize, scale: CGFloat = 2, blur: CGFloat = 0, pad: CGFloat = 0,
                     _ body: (CGContext) -> Void) -> CGImage? {
        if let key, let hit = cache[key] { return hit }
        let w = Int(((size.width + 2 * pad) * scale).rounded()), h = Int(((size.height + 2 * pad) * scale).rounded())
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: pad, y: pad)
        body(ctx)
        guard var image = ctx.makeImage() else { return nil }
        if blur > 0, let b = blurred(image, radius: Double(blur * scale)) { image = b }
        if let key {
            if cache.count > 80 { cache.removeAll() }
            cache[key] = image
        }
        return image
    }

    /// 高斯模糊：放在无限大的透明底上再模糊，边缘自然淡出成透明，裁回原尺寸。
    static func blurred(_ image: CGImage, radius: Double) -> CGImage? {
        let input = CIImage(cgImage: image)
        guard let f = CIFilter(name: "CIGaussianBlur") else { return nil }
        f.setValue(input.composited(over: CIImage(color: .clear)), forKey: kCIInputImageKey)
        f.setValue(radius, forKey: kCIInputRadiusKey)
        guard let out = f.outputImage?.cropped(to: input.extent) else { return nil }
        return ciContext.createCGImage(out, from: input.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }
}

/// 不规则闪动的关键帧（同效果图的 @keyframes scint / flick / lampflick）。
enum FlickerTable {
    /// 星星、浮游生物：0.45…1 之间无规律地闪。
    static let scint: (times: [Double], values: [Double]) =
        ([0, 0.09, 0.17, 0.31, 0.38, 0.52, 0.61, 0.74, 0.86, 1], [0.9, 0.45, 1, 0.7, 0.95, 0.5, 1, 0.62, 0.98, 0.9])
    /// 火光：亮度跳动。
    static let flick: (times: [Double], values: [Double]) =
        ([0, 0.11, 0.19, 0.33, 0.41, 0.58, 0.66, 0.79, 0.88, 1], [0.86, 1, 0.74, 0.96, 0.8, 1, 0.76, 0.97, 0.82, 0.86])
    /// 灯笼：纸罩里的火苗让整盏灯轻轻明暗。
    static let lamp: (times: [Double], values: [Double]) =
        ([0, 0.11, 0.23, 0.37, 0.48, 0.63, 0.77, 0.89, 1], [0.92, 1, 0.86, 0.98, 0.9, 1, 0.87, 0.97, 0.92])
}

extension CGContext {
    /// 画一条 SVG 路径（设计坐标）。
    func fill(_ d: String, _ color: CGColor) {
        addPath(SVGPath.path(d)); setFillColor(color); fillPath()
    }

    func strokeSVG(_ d: String, _ color: CGColor, width: CGFloat) {
        addPath(SVGPath.path(d)); setStrokeColor(color); setLineWidth(width); setLineCap(.round); strokePath()
    }

    /// 竖向 / 任意方向线性渐变，裁在 path 里。
    func fillGradient(_ path: CGPath, stops: [(CGFloat, CGColor)], from: CGPoint, to: CGPoint) {
        saveGState()
        addPath(path); clip()
        if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: stops.map(\.1) as CFArray, locations: stops.map(\.0)) {
            drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        restoreGState()
    }
}
