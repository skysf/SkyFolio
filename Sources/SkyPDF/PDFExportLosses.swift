import CoreGraphics
import PDFKit

/// 原文件里 PDFKit 写不出来的东西。PDFKit 自己不说有没有，直接看文件的目录对象。
enum PDFExportLosses {
    static func find(in document: PDFDocument) -> Set<PDFExportLoss> {
        Set((hasSignature(document) ? [.signature] : []) + (hasAttachments(document) ? [.attachments] : []))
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

    /// 签过名没有。看两处：类型是 Sig、而且真的签了（有值）的字段，不管它叫什么、有没有名字；目录里的 Perms，作者认证和
    /// Adobe 开的权限只登记在那里。留着没签的签名栏不算：导出以后它没有什么可失效的。
    static func hasSignature(_ document: PDFDocument) -> Bool {
        var permissions: CGPDFDictionaryRef?, form: CGPDFDictionaryRef?, roots: CGPDFArrayRef?
        guard let catalog = document.documentRef?.catalog else { return false }
        if CGPDFDictionaryGetDictionary(catalog, "Perms", &permissions), let permissions, CGPDFDictionaryGetCount(permissions) > 0 { return true }
        guard CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form), let form, CGPDFDictionaryGetArray(form, "Fields", &roots), let roots else { return false }
        // 不用递归，套多深都行。坏文件里子项会指回上级，看过的不再看。
        var pending = [(nodes: roots, isSignature: false, hasValue: false)], seen: Set<CGPDFDictionaryRef> = []
        while let (nodes, inheritsType, inheritsValue) = pending.popLast() {
            for index in 0..<CGPDFArrayGetCount(nodes) {
                var node: CGPDFDictionaryRef?, type: UnsafePointer<CChar>?, value: CGPDFObjectRef?, kids: CGPDFArrayRef?
                guard CGPDFArrayGetDictionary(nodes, index, &node), let node, seen.insert(node).inserted else { continue }
                var isSignature = inheritsType, hasValue = inheritsValue
                if CGPDFDictionaryGetName(node, "FT", &type), let type { isSignature = strcmp(type, "Sig") == 0 }
                if CGPDFDictionaryGetObject(node, "V", &value), let value { hasValue = CGPDFObjectGetType(value) != .null }
                if isSignature, hasValue { return true }
                if CGPDFDictionaryGetArray(node, "Kids", &kids), let kids { pending.append((kids, isSignature, hasValue)) }
            }
        }
        return false
    }

    /// 重写以后，自定义的页码、图层、特殊的链接动作、不许打印和复制的限制少了没有。拿写好的文件和原来的比，不是猜：
    /// 系统现在保得住限制，保不住前三样（2026-12-24 实测），以后变了也说得准。
    static func hasLostFeatures(_ document: PDFDocument, map: PDFPageMap, exported: PDFDocument) throws -> Bool {
        if exported.accessPermissions.rawValue & ~document.accessPermissions.rawValue != 0 { return true }
        if layers(document) > 0, layers(exported) == 0 { return true }
        for (index, number) in map.kept.enumerated() {
            if index % 64 == 0 { try Task.checkCancellation() }
            let page = map.originals[number], new = exported.page(at: index)
            // 页码就是第几页的不算自定义：只导出几页，它本来就会变。
            if let label = page.label, label != "\(number + 1)", label != new?.label { return true }
            var left = try actions(new?.pageRef)
            for action in try actions(page.pageRef) {
                guard let place = left.firstIndex(of: action) else { return true }
                left.remove(at: place)
            }
        }
        return false
    }

    private static func layers(_ document: PDFDocument) -> Int {
        var properties: CGPDFDictionaryRef?, groups: CGPDFArrayRef?
        guard let catalog = document.documentRef?.catalog, CGPDFDictionaryGetDictionary(catalog, "OCProperties", &properties), let properties,
              CGPDFDictionaryGetArray(properties, "OCGs", &groups), let groups else { return 0 }
        return CGPDFArrayGetCount(groups)
    }

    /// 页上的链接和按钮要做的事，跳到这份文件里别处的除外：那种单独核对，指到没导出的页的本来就要去掉。
    private static func actions(_ page: CGPDFPage?) throws -> [String] {
        var annotations: CGPDFArrayRef?
        guard let dictionary = page?.dictionary, CGPDFDictionaryGetArray(dictionary, "Annots", &annotations), let annotations else { return [] }
        return try (0..<CGPDFArrayGetCount(annotations)).flatMap { index -> [String] in
            if index % 256 == 0 { try Task.checkCancellation() }
            var annotation: CGPDFDictionaryRef?, action: CGPDFDictionaryRef?
            guard CGPDFArrayGetDictionary(annotations, index, &annotation), let annotation, CGPDFDictionaryGetDictionary(annotation, "A", &action) else { return [] }
            var names: [String] = [], next = action, seen: Set<CGPDFDictionaryRef> = []
            // 一个动作后面可以再接一个，写成一串或者一列。接几十个的没见过，不跟到底；坏文件里会接回自己。
            while let current = next, seen.count < 32, seen.insert(current).inserted {
                var kind: UnsafePointer<CChar>?, list: CGPDFArrayRef?, following: CGPDFDictionaryRef?
                if CGPDFDictionaryGetName(current, "S", &kind), let kind { names.append(String(cString: kind)) }
                if CGPDFDictionaryGetArray(current, "Next", &list), let list { CGPDFArrayGetDictionary(list, 0, &following) } else {
                    CGPDFDictionaryGetDictionary(current, "Next", &following)
                }
                next = following
            }
            return names.filter { $0 != "GoTo" }
        }
    }
}
