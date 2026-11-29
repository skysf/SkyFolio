import CoreFoundation
import Foundation

/// 认文字编码：带 BOM 的按 BOM；整份是合法 UTF-8 就是 UTF-8；否则当 GB18030
/// （国内 Excel 和银行导出的 csv 多是 GBK，GB18030 是它的超集）。
public enum TextEncodingSniffer {
    public static let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))

    public static func decode(_ data: Data) -> (text: String, encoding: String.Encoding, byteOrderMark: Bool)? {
        let boms: [([UInt8], String.Encoding)] = [([0xEF, 0xBB, 0xBF], .utf8), ([0xFF, 0xFE], .utf16LittleEndian),
                                                   ([0xFE, 0xFF], .utf16BigEndian)]
        for (bom, encoding) in boms where data.starts(with: bom) {
            guard let text = String(data: data.dropFirst(bom.count), encoding: encoding) else { return nil }
            return (text, encoding, true)
        }
        if let text = String(data: data, encoding: .utf8) { return (text, .utf8, false) }
        if let text = String(data: data, encoding: gb18030) { return (text, gb18030, false) }
        return nil
    }
}
