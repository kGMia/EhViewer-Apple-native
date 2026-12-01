//
//  GalleryCoverEffects.swift
//  ehviewer apple
//
//  画廊封面边缘采色、光晕与弹性按压样式
//

import SwiftUI
import ImageIO
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 以线性 RGB 平均实际可见裁剪区域的边缘色，再转换回 sRGB。
/// alpha 是依据亮度和色彩浓度计算的强度：过暗或接近灰色的边缘会更透明，
/// 避免封面周围形成脏黑色光晕。
struct CoverGlowColor: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    var luminance: Double {
        0.2126 * red + 0.7152 * green + 0.0722 * blue
    }

    static func average(_ colors: CoverGlowColor...) -> CoverGlowColor {
        guard !colors.isEmpty else {
            return CoverGlowColor(red: 0, green: 0, blue: 0, alpha: 0)
        }
        let count = Double(colors.count)
        return CoverGlowColor(
            red: colors.reduce(0) { $0 + $1.red } / count,
            green: colors.reduce(0) { $0 + $1.green } / count,
            blue: colors.reduce(0) { $0 + $1.blue } / count,
            alpha: colors.reduce(0) { $0 + $1.alpha } / count
        )
    }

    /// 浅色背景会吞掉高明度反射。保持色相的同时压低极亮中间调、提高
    /// 淡色的饱和度，使彩色光晕可见；深色边缘则保留其自然暗度。
    func adaptedForLightBackground() -> CoverGlowColor {
        let sourceLuminance = luminance
        let saturationGain = sourceLuminance > 0.58 ? 1.55 : 1.18
        var adjustedRed = sourceLuminance + (red - sourceLuminance) * saturationGain
        var adjustedGreen = sourceLuminance + (green - sourceLuminance) * saturationGain
        var adjustedBlue = sourceLuminance + (blue - sourceLuminance) * saturationGain

        if sourceLuminance > 0.72 {
            let adjustedLuminance = 0.2126 * adjustedRed
                + 0.7152 * adjustedGreen
                + 0.0722 * adjustedBlue
            let scale = 0.78 / max(adjustedLuminance, 0.001)
            adjustedRed *= scale
            adjustedGreen *= scale
            adjustedBlue *= scale
        }

        return CoverGlowColor(
            red: min(1, max(0, adjustedRed)),
            green: min(1, max(0, adjustedGreen)),
            blue: min(1, max(0, adjustedBlue)),
            alpha: sourceLuminance > 0.58 ? max(alpha, 0.78) : max(0.46, alpha * 0.72)
        )
    }
}

struct CoverGlowPalette: Equatable, Sendable {
    let topLeading: CoverGlowColor
    let top: CoverGlowColor
    let topTrailing: CoverGlowColor
    let leading: CoverGlowColor
    let trailing: CoverGlowColor
    let bottomLeading: CoverGlowColor
    let bottom: CoverGlowColor
    let bottomTrailing: CoverGlowColor

    var averageColor: CoverGlowColor {
        CoverGlowColor.average(
            topLeading, top, topTrailing, leading,
            trailing, bottomLeading, bottom, bottomTrailing
        )
    }

    func adaptedForLightBackground() -> CoverGlowPalette {
        CoverGlowPalette(
            topLeading: topLeading.adaptedForLightBackground(),
            top: top.adaptedForLightBackground(),
            topTrailing: topTrailing.adaptedForLightBackground(),
            leading: leading.adaptedForLightBackground(),
            trailing: trailing.adaptedForLightBackground(),
            bottomLeading: bottomLeading.adaptedForLightBackground(),
            bottom: bottom.adaptedForLightBackground(),
            bottomTrailing: bottomTrailing.adaptedForLightBackground()
        )
    }
}

struct SendableCGImage: @unchecked Sendable {
    let value: CGImage
}

/// 封面按压只改变已合成的图层变换，不重新采样 MeshGradient；
/// 因此封面与泛光会一起弹性收缩，不会增加解码/模糊负担。
struct ElasticCoverButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .brightness(configuration.isPressed ? -0.025 : 0)
            .animation(
                reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.66),
                value: configuration.isPressed
            )
    }
}

/// 同一封面会同时参与完整与紧凑标题过渡；缓存和合并采样任务，避免滚动时
/// 对同一张位图重复创建颜色空间和像素缓冲区。
actor CoverGlowPaletteCache {
    static let shared = CoverGlowPaletteCache()

    private var values: [String: CoverGlowPalette] = [:]
    private var insertionOrder: [String] = []
    private var inFlight: [String: Task<CoverGlowPalette?, Never>] = [:]
    private let countLimit = 80

    func palette(
        for key: String,
        image: SendableCGImage,
        targetAspect: CGFloat
    ) async -> CoverGlowPalette? {
        if let cached = values[key] { return cached }
        if let task = inFlight[key] { return await task.value }

        let task = Task.detached(priority: .utility) {
            CoverEdgeSampler.sample(image.value, targetAspect: targetAspect)
        }
        inFlight[key] = task
        let palette = await task.value
        inFlight[key] = nil

        if let palette {
            if values.count >= countLimit, let oldest = insertionOrder.first {
                insertionOrder.removeFirst()
                values[oldest] = nil
            }
            values[key] = palette
            insertionOrder.append(key)
        }
        return palette
    }
}

enum CoverEdgeSampler {
    private enum EdgeRegion {
        case topLeading, top, topTrailing
        case leading, trailing
        case bottomLeading, bottom, bottomTrailing
    }

    nonisolated static func sample(_ image: CGImage, targetAspect: CGFloat) -> CoverGlowPalette? {
        guard image.width > 1, image.height > 1, targetAspect > 0 else { return nil }

        let crop = aspectFillCropRect(
            imageSize: CGSize(width: image.width, height: image.height),
            targetAspect: targetAspect
        ).integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard crop.width > 1, crop.height > 1,
              let cropped = image.cropping(to: crop) else { return nil }

        // 只需一张很小的 sRGB 位图即可稳定取得色彩；先裁剪再降采样，确保
        // 得到的是屏幕上真正显示的边缘，而不是被 aspectFill 隐藏的像素。
        let sampleWidth = 48
        let sampleHeight = max(32, min(96, Int((CGFloat(sampleWidth) / targetAspect).rounded())))
        let bytesPerRow = sampleWidth * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * sampleHeight)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        let drewImage = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let baseAddress = bytes.baseAddress,
                  let context = CGContext(
                    data: baseAddress,
                    width: sampleWidth,
                    height: sampleHeight,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    // 明确固定为 RGBA 字节顺序。仅指定 premultipliedLast 时，
                    // 在小端 CPU 上可能以不同内存顺序读取，造成红蓝通道偏差。
                    bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
                        | CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            context.interpolationQuality = .medium
            // CGBitmapContext 的首行与 CGImage 首行一致。额外的垂直翻转会把
            // 封面顶部颜色错误地分配给底部泛光，因此直接按原始行序绘制。
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight))
            return true
        }
        guard drewImage else { return nil }

        return CoverGlowPalette(
            topLeading: average(region: .topLeading, pixels: pixels, width: sampleWidth, height: sampleHeight),
            top: average(region: .top, pixels: pixels, width: sampleWidth, height: sampleHeight),
            topTrailing: average(region: .topTrailing, pixels: pixels, width: sampleWidth, height: sampleHeight),
            leading: average(region: .leading, pixels: pixels, width: sampleWidth, height: sampleHeight),
            trailing: average(region: .trailing, pixels: pixels, width: sampleWidth, height: sampleHeight),
            bottomLeading: average(region: .bottomLeading, pixels: pixels, width: sampleWidth, height: sampleHeight),
            bottom: average(region: .bottom, pixels: pixels, width: sampleWidth, height: sampleHeight),
            bottomTrailing: average(region: .bottomTrailing, pixels: pixels, width: sampleWidth, height: sampleHeight)
        )
    }

    nonisolated static func aspectFillCropRect(imageSize: CGSize, targetAspect: CGFloat) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, targetAspect > 0 else { return .zero }
        let sourceAspect = imageSize.width / imageSize.height
        if sourceAspect > targetAspect {
            let cropWidth = imageSize.height * targetAspect
            return CGRect(
                x: (imageSize.width - cropWidth) / 2,
                y: 0,
                width: cropWidth,
                height: imageSize.height
            )
        }
        let cropHeight = imageSize.width / targetAspect
        return CGRect(
            x: 0,
            y: (imageSize.height - cropHeight) / 2,
            width: imageSize.width,
            height: cropHeight
        )
    }

    nonisolated private static func average(
        region: EdgeRegion,
        pixels: [UInt8],
        width: Int,
        height: Int
    ) -> CoverGlowColor {
        let thickness = max(2, min(width, height) / 14)
        let firstX = width / 3
        let secondX = width * 2 / 3
        let firstY = height / 3
        let secondY = height * 2 / 3

        var linearRed = 0.0
        var linearGreen = 0.0
        var linearBlue = 0.0
        var totalWeight = 0.0
        for y in 0..<height {
            for x in 0..<width where includes(
                x: x,
                y: y,
                region: region,
                thickness: thickness,
                firstX: firstX,
                secondX: secondX,
                firstY: firstY,
                secondY: secondY,
                width: width,
                height: height
            ) {
                let offset = (y * width + x) * 4
                let alpha = Double(pixels[offset + 3]) / 255
                guard alpha > 0.01 else { continue }
                // CGContext 输出预乘 alpha；先还原通道再在线性光空间加权。
                let red = min(1, Double(pixels[offset]) / 255 / alpha)
                let green = min(1, Double(pixels[offset + 1]) / 255 / alpha)
                let blue = min(1, Double(pixels[offset + 2]) / 255 / alpha)
                linearRed += linearize(red) * alpha
                linearGreen += linearize(green) * alpha
                linearBlue += linearize(blue) * alpha
                totalWeight += alpha
            }
        }
        guard totalWeight > 0 else {
            return CoverGlowColor(red: 0, green: 0, blue: 0, alpha: 0)
        }

        var red = encode(linearRed / totalWeight)
        var green = encode(linearGreen / totalWeight)
        var blue = encode(linearBlue / totalWeight)
        let luminance = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        let maximum = max(red, green, blue)
        let minimum = min(red, green, blue)
        let chroma = maximum - minimum

        // 反射光应保留物体本来的色相，只做轻微饱和度补偿与中间调校正。
        // 过强的饱和/伽马会使综合色偏色，尤其容易把肤色推向橙红。
        let saturationGain = 1.12
        red = pow(clamp(luminance + (red - luminance) * saturationGain), 0.96)
        green = pow(clamp(luminance + (green - luminance) * saturationGain), 0.96)
        blue = pow(clamp(luminance + (blue - luminance) * saturationGain), 0.96)

        let brightnessWeight = 0.22 + 0.78 * smoothstep(0.035, 0.52, luminance)
        let colorWeight = 0.62 + 0.38 * smoothstep(0.02, 0.28, chroma)
        return CoverGlowColor(
            red: clamp(red),
            green: clamp(green),
            blue: clamp(blue),
            alpha: clamp(brightnessWeight * colorWeight)
        )
    }

    nonisolated private static func includes(
        x: Int,
        y: Int,
        region: EdgeRegion,
        thickness: Int,
        firstX: Int,
        secondX: Int,
        firstY: Int,
        secondY: Int,
        width: Int,
        height: Int
    ) -> Bool {
        switch region {
        case .topLeading:
            return (y < thickness && x < firstX) || (x < thickness && y < firstY)
        case .top:
            return y < thickness && x >= firstX && x < secondX
        case .topTrailing:
            return (y < thickness && x >= secondX) || (x >= width - thickness && y < firstY)
        case .leading:
            return x < thickness && y >= firstY && y < secondY
        case .trailing:
            return x >= width - thickness && y >= firstY && y < secondY
        case .bottomLeading:
            return (y >= height - thickness && x < firstX)
                || (x < thickness && y >= secondY)
        case .bottom:
            return y >= height - thickness && x >= firstX && x < secondX
        case .bottomTrailing:
            return (y >= height - thickness && x >= secondX)
                || (x >= width - thickness && y >= secondY)
        }
    }

    nonisolated private static func linearize(_ value: Double) -> Double {
        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    nonisolated private static func encode(_ value: Double) -> Double {
        value <= 0.0031308 ? value * 12.92 : 1.055 * pow(value, 1 / 2.4) - 0.055
    }

    nonisolated private static func smoothstep(_ lower: Double, _ upper: Double, _ value: Double) -> Double {
        let t = clamp((value - lower) / (upper - lower))
        return t * t * (3 - 2 * t)
    }

    nonisolated private static func clamp(_ value: Double) -> Double {
        min(1, max(0, value))
    }
}

