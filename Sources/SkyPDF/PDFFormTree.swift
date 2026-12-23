import CoreGraphics
import PDFKit

/// 文件里登记的一个表单字段。类型、值和只读可以写在上级，由下级继承。
struct PDFFormField: Equatable {
    var type = ""
    /// 多选列表有好几个值，别的最多一个。
    var values: [String] = []
    var isReadOnly = false
}

/// 文件里登记的全部表单字段，直接看目录对象的 AcroForm / Fields。
/// 不能只问 PDFKit：它按页面上的栏认表单，登记丢了照样显示、照样能填，别的阅读器却可能不当它是表单（2026-12-24 用 Poppler 查出来的）。
struct PDFFormTree {
    /// 全名（上下级用点连）→ 字段。
    private(set) var fields: [String: PDFFormField] = [:]
    /// 全名 → 每一级自己的名字。名字里可能本来就有点，不能靠拆全名得到。
    private(set) var paths: [String: [String]] = [:]
    /// 太多或者太深，没看完。
    private(set) var isTruncated = false

    init(_ document: PDFDocument) {
        var form: CGPDFDictionaryRef?, roots: CGPDFArrayRef?
        guard let catalog = document.documentRef?.catalog, CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form), let form,
              CGPDFDictionaryGetArray(form, "Fields", &roots), let roots else { return }
        // 坏文件里子项可能指回自己，限定看多少个、多深。
        var budget = 100_000
        walk(roots, path: [], inherited: PDFFormField(), depth: 0, budget: &budget)
    }

    private mutating func walk(_ nodes: CGPDFArrayRef, path: [String], inherited: PDFFormField, depth: Int, budget: inout Int) {
        guard depth < 32 else { isTruncated = true; return }
        for index in 0..<CGPDFArrayGetCount(nodes) {
            budget -= 1
            guard budget > 0 else { isTruncated = true; return }
            var node: CGPDFDictionaryRef?, title: CGPDFStringRef?, kids: CGPDFArrayRef?
            guard CGPDFArrayGetDictionary(nodes, index, &node), let node else { continue }
            var field = inherited, flags: CGPDFInteger = 0, type: UnsafePointer<CChar>?, value: CGPDFObjectRef?
            if CGPDFDictionaryGetName(node, "FT", &type), let type { field.type = String(cString: type) }
            if CGPDFDictionaryGetInteger(node, "Ff", &flags) { field.isReadOnly = flags & 1 != 0 }
            if CGPDFDictionaryGetObject(node, "V", &value), let value { field.values = Self.texts(value) }
            var own = path
            // 没有名字的子项是同一个字段在页面上的几个栏（单选组就是），名字和值都在上一级。
            if CGPDFDictionaryGetString(node, "T", &title), let title, let name = CGPDFStringCopyTextString(title) as String? {
                own.append(name)
                let full = own.joined(separator: ".")
                fields[full] = field
                paths[full] = own
            }
            if CGPDFDictionaryGetArray(node, "Kids", &kids), let kids {
                walk(kids, path: own, inherited: field, depth: depth + 1, budget: &budget)
            }
        }
    }

    private static func texts(_ object: CGPDFObjectRef) -> [String] {
        var string: CGPDFStringRef?, name: UnsafePointer<CChar>?, array: CGPDFArrayRef?
        switch CGPDFObjectGetType(object) {
        case .string:
            guard CGPDFObjectGetValue(object, .string, &string), let string, let text = CGPDFStringCopyTextString(string) as String? else { return [] }
            return text.isEmpty ? [] : [text]
        case .name:
            guard CGPDFObjectGetValue(object, .name, &name), let name else { return [] }
            return [String(cString: name)]
        case .array:
            guard CGPDFObjectGetValue(object, .array, &array), let array else { return [] }
            return (0..<CGPDFArrayGetCount(array)).flatMap { index in
                var item: CGPDFObjectRef?
                // 只有一层：值是文字的列表，不会再套列表。
                guard CGPDFArrayGetObject(array, index, &item), let item, CGPDFObjectGetType(item) != .array else { return [String]() }
                return texts(item)
            }
        case .null: return []
        // 签名是一个字典，长文字可以是一段数据流：这里只要知道有。
        default: return ["present"]
        }
    }
}
