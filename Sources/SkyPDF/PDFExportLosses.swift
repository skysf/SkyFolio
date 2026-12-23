import CoreGraphics
import PDFKit

/// 原文件里 PDFKit 写不出来的东西。PDFKit 自己不说有没有，直接看文件的目录对象。
enum PDFExportLosses {
    static func find(in document: PDFDocument) -> [PDFExportLoss] {
        (hasSignature(document) ? [.signature] : []) + (hasAttachments(document) ? [.attachments] : [])
    }

    /// 夹带的附件都登记在 Names / EmbeddedFiles 这棵树上，叶子放 Names，枝放 Kids。
    /// 贴在页面上的附件是注释，会跟着页搬过去，不算。
    private static func hasAttachments(_ document: PDFDocument) -> Bool {
        var names: CGPDFDictionaryRef?, files: CGPDFDictionaryRef?, leaves: CGPDFArrayRef?, branches: CGPDFArrayRef?
        guard let catalog = document.documentRef?.catalog, CGPDFDictionaryGetDictionary(catalog, "Names", &names), let names,
              CGPDFDictionaryGetDictionary(names, "EmbeddedFiles", &files), let files else { return false }
        if CGPDFDictionaryGetArray(files, "Names", &leaves), let leaves, CGPDFArrayGetCount(leaves) > 0 { return true }
        if CGPDFDictionaryGetArray(files, "Kids", &branches), let branches, CGPDFArrayGetCount(branches) > 0 { return true }
        return false
    }

    /// 类型是 Sig、而且真的签了（有值）的表单字段。留着没签的签名栏不算：导出以后它没有什么可失效的。
    /// 字段多到没看完时当作有：宁可多说一句，不能让签名悄悄失效。
    private static func hasSignature(_ document: PDFDocument) -> Bool {
        let tree = PDFFormTree(document)
        return tree.isTruncated || tree.fields.values.contains { $0.type == "Sig" && !$0.values.isEmpty }
    }
}
