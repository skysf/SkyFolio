import Foundation
import SkyDocs

/// 给 AI 读的文字。每页一个二级标题（Page 1、Page 2……），下面是这一页的段落，沿用文档工具的章节和块编号。
/// 没有文字层的页（扫描件）写进 unreadable，不能让 AI 以为那页是空白。
public enum PDFTextReader {
    public static func read(_ bytes: Data) throws -> DocumentModel {
        _ = try PDFSource.open(bytes)
        return DocumentModel(blocks: []) // 契约占位：核心那一路实现。
    }
}
