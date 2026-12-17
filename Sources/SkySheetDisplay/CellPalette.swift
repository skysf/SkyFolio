import Foundation

/// 格子在屏幕上的底色、网格线，以及深色外观下要调亮的字色和边框色。Mac、iPhone、iPad 共用（2026-12-17 作者定）。
///
/// 浅色外观和以前一模一样：白底、文件里的颜色原样画（网格线颜色由各端自己定，Mac 的像素核对靠它不变）。
/// 深色外观下格子也变深，和窗口其余部分、官网的深色截图一致：
/// - 没填色的格子用深色纸底（FolioTheme.paper 的深色值），网格线比底色稍亮；
/// - 文件自己的填充色照原样画，填了色的格子里的字也照原样（浅底深字、深底浅字都是文件作者配好的）；
/// - 没填色的格子里，字色和深底对比不够的（默认黑字、深蓝标题、数字格式里的 [Blue]）只在屏幕上调亮：
///   保留色相和饱和度，提高亮度到对比度 7:1；近乎纯黑的（默认字色）直接用深色外观的正文色；
/// - 边框同理，对比度到 4.5:1。
/// 只改屏幕上的颜色，文件一个字节不动，存回去的还是文件原来写的颜色。
public struct CellPalette: Sendable, Equatable {
    public let isDark: Bool
    /// 没填色的格子的底色。
    public let background: RGBAColor
    /// 深色外观的网格线；浅色外观各端沿用自己原来的颜色。
    public let gridLine: RGBAColor
    /// 深色外观的正文色（FolioTheme.ink 的深色值）：默认的黑字换成它。
    private let ink: RGBAColor

    public static let light = CellPalette(isDark: false, background: .white, gridLine: RGBAColor(hex: "E0E0E0")!, ink: .black)
    public static let dark = CellPalette(isDark: true, background: RGBAColor(hex: "302826")!, gridLine: RGBAColor(hex: "4A3C37")!,
                                         ink: RGBAColor(hex: "FFEBDC")!)

    /// 文字对没填色的深底至少要这么高的对比度（WCAG AAA 正文）。
    static let textContrast = 7.0
    /// 边框是图形，不用像字那么高，和填色区别开就行（WCAG 4.5:1 也够非文字元素）。
    static let edgeContrast = 4.5

    /// 格子的底色：文件填了色就是那个色，没填就是这套的底色。
    public func fill(_ fill: RGBAColor?) -> RGBAColor { fill ?? background }

    /// 屏幕上用什么颜色画字。`fill` 是格子自己的填充色（nil 表示没填）。
    public func text(_ color: RGBAColor, fill: RGBAColor?) -> RGBAColor {
        guard isDark, fill == nil else { return color }
        if Self.isNearBlack(color) { return ink }
        return Self.lightened(color, against: background, contrast: Self.textContrast)
    }

    /// 屏幕上用什么颜色画边框。
    public func edge(_ color: RGBAColor) -> RGBAColor {
        guard isDark else { return color }
        return Self.lightened(color, against: background, contrast: Self.edgeContrast)
    }

    // MARK: - 颜色计算

    /// 两种颜色的对比度（WCAG 2 的定义），1 到 21。
    public static func contrast(_ first: RGBAColor, _ second: RGBAColor) -> Double {
        let a = luminance(first), b = luminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    static func luminance(_ color: RGBAColor) -> Double {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
    }

    private static func isNearBlack(_ color: RGBAColor) -> Bool {
        max(color.red, color.green, color.blue) <= 0.1
    }

    /// 对比度已经够就原样返回；不够就保持色相、饱和度，把亮度往上调到刚好够（二分，最多到白色）。
    static func lightened(_ color: RGBAColor, against background: RGBAColor, contrast target: Double) -> RGBAColor {
        guard contrast(color, background) < target else { return color }
        let (hue, saturation, lightness) = hsl(color)
        var low = lightness, high = 1.0
        for _ in 0..<20 {
            let middle = (low + high) / 2
            if contrast(rgb(hue, saturation, middle, alpha: color.alpha), background) >= target { high = middle } else { low = middle }
        }
        return rgb(hue, saturation, high, alpha: color.alpha)
    }

    private static func hsl(_ color: RGBAColor) -> (Double, Double, Double) {
        let high = max(color.red, color.green, color.blue), low = min(color.red, color.green, color.blue)
        let lightness = (high + low) / 2
        guard high > low else { return (0, 0, lightness) }
        let delta = high - low
        let saturation = lightness > 0.5 ? delta / (2 - high - low) : delta / (high + low)
        var hue: Double
        if high == color.red { hue = (color.green - color.blue) / delta + (color.green < color.blue ? 6 : 0) }
        else if high == color.green { hue = (color.blue - color.red) / delta + 2 }
        else { hue = (color.red - color.green) / delta + 4 }
        hue /= 6
        return (hue, saturation, lightness)
    }

    private static func rgb(_ hue: Double, _ saturation: Double, _ lightness: Double, alpha: Double) -> RGBAColor {
        guard saturation > 0 else { return RGBAColor(red: lightness, green: lightness, blue: lightness, alpha: alpha) }
        let q = lightness < 0.5 ? lightness * (1 + saturation) : lightness + saturation - lightness * saturation
        let p = 2 * lightness - q
        func channel(_ offset: Double) -> Double {
            var t = hue + offset
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6 { return p + (q - p) * 6 * t }
            if t < 1.0 / 2 { return q }
            if t < 2.0 / 3 { return p + (q - p) * (2.0 / 3 - t) * 6 }
            return p
        }
        return RGBAColor(red: channel(1.0 / 3), green: channel(0), blue: channel(-1.0 / 3), alpha: alpha)
    }
}
