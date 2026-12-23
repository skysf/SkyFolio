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

    /// 类型是 Sig、而且真的签了（有 V）的表单字段。留着没签的签名栏不算：导出以后它没有什么可失效的。
    private static func hasSignature(_ document: PDFDocument) -> Bool {
        guard let catalog = document.documentRef?.catalog else { return false }
        var form: CGPDFDictionaryRef?, fields: CGPDFArrayRef?
        guard CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form), let form,
              CGPDFDictionaryGetArray(form, "Fields", &fields), let fields else { return false }
        // 坏文件里子项可能指回自己，限定看多少个。
        var budget = 100_000
        func signed(_ fields: CGPDFArrayRef, inheritedType: String?, depth: Int) -> Bool {
            for index in 0..<CGPDFArrayGetCount(fields) {
                var field: CGPDFDictionaryRef?
                budget -= 1
                guard budget > 0, depth < 32, CGPDFArrayGetDictionary(fields, index, &field), let field else { continue }
                var name: UnsafePointer<CChar>?, value: CGPDFDictionaryRef?, kids: CGPDFArrayRef?
                let type = CGPDFDictionaryGetName(field, "FT", &name) ? name.map { String(cString: $0) } : inheritedType
                if type == "Sig", CGPDFDictionaryGetDictionary(field, "V", &value) { return true }
                if CGPDFDictionaryGetArray(field, "Kids", &kids), let kids, signed(kids, inheritedType: type, depth: depth + 1) { return true }
            }
            return false
        }
        return signed(fields, inheritedType: nil, depth: 0)
    }
}
