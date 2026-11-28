import Foundation

/// 文件入口和文档状态使用同一种分类。表格仍由工作簿引擎判断实际分隔符。
public enum DocumentKind: String, CaseIterable, Sendable {
    case xlsx, csv
    case markdown = "md"

    public init?(url: URL) {
        guard let kind = Self.allCases.first(where: { $0.extensions.contains(url.pathExtension.lowercased()) }) else {
            return nil
        }
        self = kind
    }

    public var extensions: [String] {
        switch self {
        case .xlsx: ["xlsx"]
        case .csv: ["csv", "tsv"]
        case .markdown: ["md", "markdown"]
        }
    }

    public var contentTypes: [String] {
        switch self {
        case .xlsx: ["org.openxmlformats.spreadsheetml.sheet"]
        case .csv: ["public.comma-separated-values-text", "public.tab-separated-values-text"]
        case .markdown: ["net.daringfireball.markdown"]
        }
    }

    public var isWorkbook: Bool { self == .xlsx || self == .csv }
}

public enum DocumentReadError: Error, LocalizedError {
    case tooLarge, unreadableText, invalidMarkdown, readOnly

    public var errorDescription: String? {
        switch self {
        case .tooLarge: String(localized: "This document exceeds SkyFolio’s preview limit.")
        case .unreadableText: String(localized: "SkyFolio couldn’t read the document’s text encoding. It reads UTF-8, UTF-16 and GB18030.")
        case .invalidMarkdown: String(localized: "SkyFolio couldn’t parse this Markdown document.")
        case .readOnly: String(localized: "This document is read-only in SkyFolio.")
        }
    }
}

/// 在打开和文件重新载入时都限量读取，避免先把整个文件读进内存再判断。
public enum DocumentBytes {
    public static func read(_ url: URL, limit: Int) throws -> Data {
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme, userInfo: [NSURLErrorKey: url])
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw DocumentReadError.tooLarge }
        return data
    }
}
