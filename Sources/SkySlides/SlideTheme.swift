import Foundation
import SkyOPC

/// 一个颜色，带透明度。
struct SlideColor: Equatable {
    var red: Double, green: Double, blue: Double
    var alpha = 1.0

    init(red: Double, green: Double, blue: Double) { (self.red, self.green, self.blue) = (red, green, blue) }

    init?(hex: String) {
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        self.init(red: Double(value >> 16 & 255) / 255, green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
    }

    var css: String {
        func byte(_ value: Double) -> Int { Int((min(1, max(0, value)) * 255).rounded()) }
        if alpha >= 0.999 { return String(format: "#%02x%02x%02x", byte(red), byte(green), byte(blue)) }
        return "rgba(\(byte(red)),\(byte(green)),\(byte(blue)),\((alpha * 1000).rounded() / 1000))"
    }

    private var hsl: (Double, Double, Double) {
        let high = max(red, green, blue), low = min(red, green, blue), light = (high + low) / 2, span = high - low
        guard span > 0 else { return (0, 0, light) }
        let saturation = span / (1 - abs(2 * light - 1))
        let hue = high == red ? (green - blue) / span + (green < blue ? 6 : 0) : high == green ? (blue - red) / span + 2 : (red - green) / span + 4
        return (hue / 6, saturation, light)
    }

    private static func from(hue: Double, saturation: Double, light: Double) -> SlideColor {
        let saturation = min(1, max(0, saturation)), light = min(1, max(0, light))
        let q = light < 0.5 ? light * (1 + saturation) : light + saturation - light * saturation, p = 2 * light - q
        func channel(_ t: Double) -> Double {
            let t = t < 0 ? t + 1 : t > 1 ? t - 1 : t
            if t < 1 / 6 { return p + (q - p) * 6 * t }
            if t < 1 / 2 { return q }
            return t < 2 / 3 ? p + (q - p) * (2 / 3 - t) * 6 : p
        }
        return SlideColor(red: channel(hue + 1 / 3), green: channel(hue), blue: channel(hue - 1 / 3))
    }

    static func linear(_ value: Double) -> Double { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
    static func encoded(_ value: Double) -> Double {
        let value = min(1, max(0, value))
        return value <= 0.0031308 ? value * 12.92 : 1.055 * pow(value, 1 / 2.4) - 0.055
    }

    private func mapped(_ change: (Double) -> Double) -> SlideColor {
        var color = self
        (color.red, color.green, color.blue) = (Self.encoded(change(Self.linear(red))), Self.encoded(change(Self.linear(green))), Self.encoded(change(Self.linear(blue))))
        return color
    }

    /// `<a:lumMod val="75000"/>` 这些：主题色上再调深浅。
    func adjusted(by element: MarkupElement) -> SlideColor {
        guard let value = element["val"].flatMap(Double.init).map({ $0 / 100_000 }) else { return self }
        var result = self
        let (hue, saturation, light) = hsl
        func shifted(_ s: Double, _ l: Double) -> SlideColor {
            var color = Self.from(hue: hue, saturation: s, light: l)
            color.alpha = alpha
            return color
        }
        switch element.local {
        case "alpha": result.alpha = value
        case "alphaMod": result.alpha *= value
        case "alphaOff": result.alpha += value
        case "lumMod": result = shifted(saturation, light * value)
        case "lumOff": result = shifted(saturation, light + value)
        case "lum": result = shifted(saturation, value)
        case "satMod": result = shifted(saturation * value, light)
        case "satOff": result = shifted(saturation + value, light)
        // 这两个按线性亮度算，和 PowerPoint 一样：accent1（4F81BD）shade 50% 是 385D8A。
        case "shade": result = mapped { $0 * value }
        case "tint": result = mapped { 1 - (1 - $0) * value }
        default: break
        }
        return result
    }
}

/// 一页的配色和字体：主题里定义，母版上的对照表决定「背景 1」指哪个颜色。
struct SlideTheme {
    private var colors: [String: SlideColor] = [:]
    private var map: [String: String] = [:]
    private let fonts: [String: String]
    /// 形状套用的「第几号填充、线条」。
    let formats: MarkupElement?

    init(theme: MarkupElement?, map: MarkupElement?, override: MarkupElement?) {
        let elements = theme?.find("themeElements")
        for entry in elements?.find("clrScheme")?.elements ?? [] {
            guard let value = entry.elements.first else { continue }
            colors[entry.local] = value.local == "sysClr" ? value["lastClr"].flatMap(SlideColor.init(hex:)) : value["val"].flatMap(SlideColor.init(hex:))
        }
        for attribute in (override ?? map)?.attributes ?? [] where attribute.namespace == .none { self.map[attribute.name] = attribute.value }
        var fonts: [String: String] = [:]
        for (name, prefix) in [("majorFont", "+mj"), ("minorFont", "+mn")] {
            guard let font = elements?.find("fontScheme")?.find(name) else { continue }
            fonts[prefix + "-lt"] = font.find("latin")?["typeface"]
            let named = font.find("ea")?["typeface"] ?? ""
            fonts[prefix + "-ea"] = named.isEmpty ? font.elements.first { $0.local == "font" && $0["script"] == "Hans" }?["typeface"] : named
        }
        self.fonts = fonts
        formats = elements?.find("fmtScheme")
    }

    /// 主题字体的代号（`+mn-lt`）换成真名；空的是「没指定」。
    func font(_ name: String?) -> String? {
        guard let name, !name.isEmpty else { return nil }
        return name.hasPrefix("+") ? fonts[name].flatMap { $0.isEmpty ? nil : $0 } : name
    }

    /// `<a:schemeClr>`、`<a:srgbClr>`……读成颜色。`placeholder` 是「用形状自己的颜色」指的那个。
    func color(_ element: MarkupElement?, placeholder: SlideColor? = nil) -> SlideColor? {
        guard let element else { return nil }
        let value = element["val"] ?? ""
        let base: SlideColor? = switch element.local {
        case "srgbClr": SlideColor(hex: value)
        case "schemeClr": value == "phClr" ? placeholder : colors[map[value] ?? value]
        case "sysClr": element["lastClr"].flatMap(SlideColor.init(hex:)) ?? (value == "window" ? SlideColor(hex: "FFFFFF") : SlideColor(hex: "000000"))
        case "prstClr": Self.presets[value].flatMap(SlideColor.init(hex:))
        case "scrgbClr":
            SlideColor(red: Self.part(element["r"]), green: Self.part(element["g"]), blue: Self.part(element["b"]))
        default: nil
        }
        return base.map { element.elements.reduce($0) { $0.adjusted(by: $1) } }
    }

    private static func part(_ value: String?) -> Double { SlideColor.encoded((value.flatMap(Double.init) ?? 0) / 100_000) }

    /// 装着颜色的元素（solidFill、buClr……）里的那个颜色。
    func color(in holder: MarkupElement?, placeholder: SlideColor? = nil) -> SlideColor? {
        color(holder?.elements.first { ["srgbClr", "schemeClr", "sysClr", "prstClr", "scrgbClr", "hslClr"].contains($0.local) }, placeholder: placeholder)
    }

    private static let presets = [
        "black": "000000", "white": "FFFFFF", "red": "FF0000", "green": "008000", "lime": "00FF00", "blue": "0000FF", "yellow": "FFFF00", "cyan": "00FFFF",
        "magenta": "FF00FF", "gray": "808080", "grey": "808080", "silver": "C0C0C0", "maroon": "800000", "olive": "808000", "navy": "000080", "purple": "800080",
        "teal": "008080", "orange": "FFA500", "ltGray": "D3D3D3", "lightGray": "D3D3D3", "dkGray": "A9A9A9", "darkGray": "A9A9A9", "pink": "FFC0CB", "brown": "A52A2A",
        "gold": "FFD700", "tomato": "FF6347", "coral": "FF7F50", "steelBlue": "4682B4", "royalBlue": "4169E1", "dkBlue": "00008B", "dkRed": "8B0000", "dkGreen": "006400",
    ]
}
