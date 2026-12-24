import Foundation

/// 文档里的字体名 → 网页的字体。装了 Office 的机器上直接有原字体；没有的换成系统里样子最近的。
/// 先写西文字体，中文字它没有，自然落到后面的中文字体。
public enum PageFonts {
    public static func family(_ fonts: [String]) -> String {
        var names: [String] = []
        for font in fonts {
            names.append(font)
            names += substitutes[font.lowercased().replacingOccurrences(of: " ", with: "")] ?? []
        }
        var seen: Set<String> = []
        let quoted = names.filter { seen.insert($0).inserted }.map { "'" + PageText.escaped($0.replacingOccurrences(of: "'", with: "")) + "'" }
        return (quoted + ["-apple-system", "'PingFang SC'", "sans-serif"]).joined(separator: ",")
    }

    private static let substitutes: [String: [String]] = [
        "calibri": ["Carlito", "Helvetica Neue"], "calibrilight": ["Carlito", "Helvetica Neue"], "aptos": ["Helvetica Neue"], "aptosdisplay": ["Helvetica Neue"],
        "cambria": ["Caladea", "Georgia"], "segoeui": ["Helvetica Neue"], "consolas": ["Menlo"], "tahoma": ["Tahoma", "Helvetica Neue"],
        "宋体": ["SimSun", "Songti SC", "STSong"], "simsun": ["Songti SC", "STSong"], "nsimsun": ["Songti SC"], "新宋体": ["Songti SC"],
        "黑体": ["SimHei", "Heiti SC", "STHeiti"], "simhei": ["Heiti SC", "STHeiti"], "微软雅黑": ["Microsoft YaHei", "PingFang SC"], "microsoftyahei": ["PingFang SC"],
        "微软雅黑light": ["PingFang SC"], "microsoftyaheilight": ["PingFang SC"],
        "等线": ["DengXian", "PingFang SC"], "dengxian": ["PingFang SC"], "等线light": ["DengXian Light", "PingFang SC"], "dengxianlight": ["PingFang SC"],
        "楷体": ["KaiTi", "Kaiti SC", "STKaiti"], "kaiti": ["Kaiti SC", "STKaiti"], "楷体_gb2312": ["Kaiti SC", "STKaiti"], "kaiti_gb2312": ["Kaiti SC", "STKaiti"],
        "仿宋": ["FangSong", "STFangsong"], "fangsong": ["STFangsong"], "仿宋_gb2312": ["STFangsong"], "fangsong_gb2312": ["STFangsong"],
        "方正小标宋简体": ["Songti SC"], "華康明體": ["Songti TC"], "新細明體": ["PMingLiU", "Songti TC"], "pmingliu": ["Songti TC"], "microsoftjhenghei": ["PingFang TC"], "微軟正黑體": ["PingFang TC"],
        "msmincho": ["Hiragino Mincho ProN"], "ｍｓ明朝": ["Hiragino Mincho ProN"], "游明朝": ["YuMincho", "Hiragino Mincho ProN"],
        "msgothic": ["Hiragino Sans"], "ｍｓゴシック": ["Hiragino Sans"], "游ゴシック": ["YuGothic", "Hiragino Sans"], "malgungothic": ["Apple SD Gothic Neo"], "맑은고딕": ["Apple SD Gothic Neo"],
    ]
}
