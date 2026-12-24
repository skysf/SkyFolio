import Darwin
import Foundation

/// 文件入口和文档状态使用同一种分类。表格仍由工作簿引擎判断实际分隔符。
public enum DocumentKind: String, CaseIterable, Sendable {
    case xlsx, csv
    case markdown = "md"
    case word = "docx"
    case slides = "pptx"
    case pdf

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
        case .word: ["docx", "dotx", "docm"]
        case .slides: ["pptx", "potx", "pptm", "ppsx"]
        case .pdf: ["pdf"]
        }
    }

    public var contentTypes: [String] {
        switch self {
        case .xlsx: ["org.openxmlformats.spreadsheetml.sheet"]
        case .csv: ["public.comma-separated-values-text", "public.tab-separated-values-text"]
        case .markdown: ["net.daringfireball.markdown"]
        case .word: ["org.openxmlformats.wordprocessingml.document", "org.openxmlformats.wordprocessingml.template",
                     "org.openxmlformats.wordprocessingml.document.macroenabled"]
        case .slides: ["org.openxmlformats.presentationml.presentation", "org.openxmlformats.presentationml.template",
                       "org.openxmlformats.presentationml.presentation.macroenabled", "org.openxmlformats.presentationml.slideshow"]
        case .pdf: ["com.adobe.pdf"]
        }
    }

    public func contentType(for pathExtension: String) -> String? {
        guard let index = extensions.firstIndex(of: pathExtension.lowercased()) else { return nil }
        return contentTypes.count == 1 ? contentTypes[0] : contentTypes[index]
    }

    public var isWorkbook: Bool { self == .xlsx || self == .csv }
    /// 能在网页编辑器里改、整个存成一个包的。
    public var isOffice: Bool { self == .word || self == .slides }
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
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        // 检查实际打开的描述符，软链接可以正常打开，管道和设备不会让读操作卡住。
        let opened = url.withUnsafeFileSystemRepresentation { path -> (descriptor: Int32, error: Int32)? in
            guard let path else { return nil }
            let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            return (descriptor, descriptor < 0 ? errno : 0)
        }
        guard let opened else { throw CocoaError(.fileReadUnsupportedScheme, userInfo: [NSURLErrorKey: url]) }
        let descriptor = opened.descriptor
        guard descriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(opened.error), userInfo: [NSURLErrorKey: url])
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: url])
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw CocoaError(.fileReadUnsupportedScheme, userInfo: [NSURLErrorKey: url])
        }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw DocumentReadError.tooLarge }
        return data
    }
}
