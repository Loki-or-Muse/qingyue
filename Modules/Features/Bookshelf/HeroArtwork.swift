import CoreImage
import SwiftUI
import UIKit

// 青阅 1.0 书架 Hero 的取色与烤图（映匣原味，2026-12-14 用户拍板一模一样）。
//
// 一本书的 Hero 素材离线算好、缓存复用：
//   1. paint —— 封面饱和度投票主色（不是面积平均色，平均色发灰），过近似颜色库护栏；
//   2. bakedImage —— 封面通栏烤图：上部清晰，自 62% 高度起渐进模糊、38% 处全糊，
//      再自 52% 起渐隐溶入 paint、底部全为 paint。整页底 = paint，图与页无缝。
//
// 输入图片走现成封面管线（BookshelfCoverStyle / coverImageObserver 报上来的图），
// 本文件不自己加载封面。滚动/轮播时只贴图、不现算。

enum HeroArtwork {
    struct Artwork: Sendable {
        /// 整屏底色（已过护栏）。
        var paint: CoverTint.RGB
        /// 烤好的通栏图；Reduce Transparency 或烤图失败时为 nil，界面回落 paint 纯色底 + 原封面。
        var bakedImage: UIImage?
        /// paint 是否为浅色页（深字）；false 为深色页（白字）。阈值亮度 0.58，映匣同款。
        var isLightPage: Bool { CoverTint.luminance(paint) >= 0.58 }
    }

    // MARK: - 缓存

    /// 上限 ~12 张，映匣同款。key = book.id + 封面标识，换封面自动失效。
    /// 用 ConcurrentCache：NSCache 的 Sendable 被 SDK 标 unavailable，
    /// 非隔离 static let 直接持有会被 Swift 6 报 global shared mutable state。
    private static let cache = ConcurrentCache<CachedArtwork>(countLimit: 12)

    private final class CachedArtwork: Sendable {
        let artwork: Artwork
        init(_ artwork: Artwork) { self.artwork = artwork }
    }

    static func cached(key: String) -> Artwork? {
        cache.object(forKey: key)?.artwork
    }

    /// 离主线程算一本的素材并入缓存。`targetSize` 为烤图目标尺寸（通栏宽 × 约 2/3 屏高，点）。
    static func artwork(key: String, cover: UIImage, targetSize: CGSize,
                        reduceTransparency: Bool) async -> Artwork {
        if let hit = cached(key: key) { return hit }
        let made = await Task.detached(priority: .utility) {
            make(cover: cover, targetSize: targetSize, reduceTransparency: reduceTransparency)
        }.value
        cache.setObject(CachedArtwork(made), forKey: key)
        return made
    }

    static func make(cover: UIImage, targetSize: CGSize, reduceTransparency: Bool) -> Artwork {
        let paint = guardedPaint(from: cover)
        let baked = reduceTransparency ? nil : bake(cover: cover, paint: paint, targetSize: targetSize)
        return Artwork(paint: paint, bakedImage: baked)
    }

    // MARK: - 饱和度投票取色

    /// 配方（映匣 DiscoverArtwork 考据）：缩 24×36 → 只采下半部 → 剔近白近黑 →
    /// 饱和度加权（0.35 + 饱和度×1.65）→ 216 色格投票 → 最重一格加权均值。
    static func votedPaint(from cover: UIImage) -> CoverTint.RGB? {
        guard let small = resized(cover, to: CGSize(width: 24, height: 36)),
              let cg = small.cgImage else { return nil }
        let width = cg.width, height = cg.height
        guard width > 0, height > 1,
              let data = cg.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { return nil }
        let bytesPerPixel = cg.bitsPerPixel / 8
        let bytesPerRow = cg.bytesPerRow
        guard bytesPerPixel >= 3 else { return nil }

        // 216 色格 = 每通道 6 档。格内累加加权色值与权重。
        var weights = [Double](repeating: 0, count: 216)
        var sums = [(r: Double, g: Double, b: Double)](repeating: (0, 0, 0), count: 216)

        // 只采下半部（烤图下部溶进 paint，整页色要和封面下部接得上）。
        for y in (height / 2)..<height {
            for x in 0..<width {
                let offset = y * bytesPerRow + x * bytesPerPixel
                let r = Double(bytes[offset]) / 255
                let g = Double(bytes[offset + 1]) / 255
                let b = Double(bytes[offset + 2]) / 255
                let maxChannel = max(r, g, b), minChannel = min(r, g, b)
                // 剔近白（印刷字）与近黑（黑边）。
                if minChannel > 0.92 || maxChannel < 0.08 { continue }
                let saturation = maxChannel == 0 ? 0 : (maxChannel - minChannel) / maxChannel
                let weight = 0.35 + saturation * 1.65
                let cell = Int(r * 5.999) * 36 + Int(g * 5.999) * 6 + Int(b * 5.999)
                weights[cell] += weight
                sums[cell].r += r * weight
                sums[cell].g += g * weight
                sums[cell].b += b * weight
            }
        }
        guard let best = weights.indices.max(by: { weights[$0] < weights[$1] }),
              weights[best] > 0 else { return nil }
        let w = weights[best]
        return CoverTint.RGB(red: sums[best].r / w, green: sums[best].g / w, blue: sums[best].b / w)
    }

    // MARK: - 近似颜色库护栏（只兜底不接管）

    /// 八套预调色板（设计规范 1.4）。投票色异常时按色相归近，正常时原色上屏。
    private static let guardPalette: [(name: String, paint: CoverTint.RGB)] = [
        ("青绿", hex(0x1E4D46)), ("湛蓝", hex(0x274B63)), ("黛紫", hex(0x3B3355)),
        ("暖阳", hex(0x6B4A2A)), ("绯红", hex(0x5E2B33)), ("樱粉", hex(0xE8D5DA)),
        ("墨夜", hex(0x23272E)), ("素白兜底", hex(0xEEF2F0)),
    ]

    private static func hex(_ value: Int) -> CoverTint.RGB {
        CoverTint.RGB(red: Double((value >> 16) & 0xFF) / 255,
                      green: Double((value >> 8) & 0xFF) / 255,
                      blue: Double(value & 0xFF) / 255)
    }

    /// 护栏判定：饱和度 >0.85 或亮度 <0.12 / >0.92 视为异常 → 归近色板；
    /// 取不到色 → 素白兜底。阈值上线前拿真实书架封面实测调（规范 1.4）。
    static func guardedPaint(from cover: UIImage) -> CoverTint.RGB {
        guard let paint = votedPaint(from: cover) else { return guardPalette[7].paint }
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        UIColor(red: paint.red, green: paint.green, blue: paint.blue, alpha: 1)
            .getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        let luminance = CoverTint.luminance(paint)
        guard saturation > 0.85 || luminance < 0.12 || luminance > 0.92 else { return paint }
        // 按色相归近（无彩色归墨夜/素白由亮度决定）。
        if saturation < 0.15 { return luminance < 0.5 ? guardPalette[6].paint : guardPalette[7].paint }
        return guardPalette.dropLast(2).min {
            hueDistance(hue, of: $0.paint) < hueDistance(hue, of: $1.paint)
        }?.paint ?? paint
    }

    private static func hueDistance(_ hue: CGFloat, of rgb: CoverTint.RGB) -> CGFloat {
        var other: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
            .getHue(&other, saturation: &s, brightness: &b, alpha: &a)
        let diff = abs(hue - other)
        return min(diff, 1 - diff)
    }

    // MARK: - 雾化烤图

    private static let ciContext = CIContext(options: [.workingColorSpace: NSNull()])

    /// 封面按通栏裁切（锚点取上部，书名通常在上）→ 分段模糊 → 渐隐溶入 paint。
    /// 模糊用两档强度按纵向渐变 mask 混合近似「渐进模糊」，避免逐行滤镜。
    static func bake(cover: UIImage, paint: CoverTint.RGB, targetSize: CGSize) -> UIImage? {
        guard targetSize.width > 1, targetSize.height > 1,
              let cropped = topCropped(cover, to: targetSize),
              let cg = cropped.cgImage else { return nil }
        let size = CGSize(width: cg.width, height: cg.height)
        let base = CIImage(cgImage: cg)
        let extent = CGRect(origin: .zero, size: size)

        // 全糊版：半径按图宽比例，通栏大图约 28pt 等效。
        let blurRadius = max(12, size.width * 0.045)
        guard let blurred = CIFilter(name: "CIGaussianBlur", parameters: [
            kCIInputImageKey: base.clampedToExtent(), kCIInputRadiusKey: blurRadius,
        ])?.outputImage?.cropped(to: extent) else { return nil }

        // 模糊渐变：自顶部 62% 高度起渐入、38% 处（即自顶 62%+… 按规范「自 62% 起、
        // 38% 处全糊」理解为下部 38% 全糊区）全糊。CI 坐标原点在左下，故 y 自下算：
        // 全糊区为底部 38%，62% 高度处开始渐入。
        let blurMask = verticalGradient(size: size,
                                        fromY: size.height * 0.38, toY: size.height * 0.62,
                                        bottomWhite: true)
        guard let fogged = CIFilter(name: "CIBlendWithMask", parameters: [
            kCIInputImageKey: blurred, kCIInputBackgroundImageKey: base,
            kCIInputMaskImageKey: blurMask,
        ])?.outputImage else { return nil }

        // 溶色渐变：自 52% 高度起渐隐、底部全为 paint。
        let paintImage = CIImage(color: CIColor(red: paint.red, green: paint.green, blue: paint.blue))
            .cropped(to: extent)
        let fadeMask = verticalGradient(size: size,
                                        fromY: 0, toY: size.height * 0.52,
                                        bottomWhite: true)
        guard let dissolved = CIFilter(name: "CIBlendWithMask", parameters: [
            kCIInputImageKey: paintImage, kCIInputBackgroundImageKey: fogged,
            kCIInputMaskImageKey: fadeMask,
        ])?.outputImage,
              let out = ciContext.createCGImage(dissolved, from: extent) else { return nil }
        return UIImage(cgImage: out, scale: cropped.scale, orientation: .up)
    }

    /// 纵向黑白渐变 mask：y≤fromY 一端、y≥toY 另一端（CI 左下原点）。
    private static func verticalGradient(size: CGSize, fromY: CGFloat, toY: CGFloat,
                                         bottomWhite: Bool) -> CIImage {
        let white = CIColor(red: 1, green: 1, blue: 1)
        let black = CIColor(red: 0, green: 0, blue: 0)
        let filter = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: fromY),
            "inputColor0": bottomWhite ? white : black,
            "inputPoint1": CIVector(x: 0, y: toY),
            "inputColor1": bottomWhite ? black : white,
        ])
        return filter?.outputImage?.cropped(to: CGRect(origin: .zero, size: size))
            ?? CIImage(color: black).cropped(to: CGRect(origin: .zero, size: size))
    }

    // MARK: - 图片工具

    private static func resized(_ image: UIImage, to size: CGSize) -> UIImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// 按目标宽高比裁切，锚点取封面上部（竖版封面通栏铺满时保住书名区）。
    private static func topCropped(_ image: UIImage, to targetSize: CGSize) -> UIImage? {
        let scale = max(targetSize.width / image.size.width, targetSize.height / image.size.height)
        let drawn = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        // 离主线程烤图不碰 UIScreen.main（MainActor 隔离）；通栏图 scale 封顶 2 足够。
        format.scale = 2
        format.opaque = true
        return UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            image.draw(in: CGRect(x: (targetSize.width - drawn.width) / 2, y: 0,
                                  width: drawn.width, height: drawn.height))
        }
    }
}
