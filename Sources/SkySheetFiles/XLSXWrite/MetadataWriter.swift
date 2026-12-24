import Foundation
import SkyOPC

/// 动态数组的起始格要带 `cm`，指着 `xl/metadata.xml` 里说明「这是动态数组」的那一条。没有这个标记，Excel 把它当成
/// 老式数组公式（`{=…}`），大小就固定了。原来有这个部件就用现成的那条，没有合适的只往后加，已有的编号一个不动：
/// 没改过的 sheet 是原字节照抄的，还指着它们。
enum MetadataWriter {
    static let relationshipType = OOXML.relationships + "/sheetMetadata"
    static let contentType = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheetMetadata+xml"

    private static let type = "<metadataType name=\"XLDAPR\" minSupportedVersion=\"120000\" copy=\"1\" pasteAll=\"1\" pasteValues=\"1\" "
        + "merge=\"1\" splitFirst=\"1\" rowColShift=\"1\" clearFormats=\"1\" clearComments=\"1\" assign=\"1\" coerce=\"1\" cellMeta=\"1\"/>"
    private static let block = "<bk><extLst><ext uri=\"{bdbb8cdc-fa1e-496e-a857-3c3f30c029c3}\"><xda:dynamicArrayProperties "
        + "xmlns:xda=\"\(MetadataPart.dynamicArrayNamespace)\" fDynamic=\"1\" fCollapsed=\"0\"/></ext></extLst></bk>"

    static var fresh: Data {
        Data((OOXML.declaration + "<metadata xmlns=\"\(OOXML.main)\"><metadataTypes count=\"1\">\(type)</metadataTypes>"
              + "<futureMetadata name=\"XLDAPR\" count=\"1\">\(block)</futureMetadata>"
              + "<cellMetadata count=\"1\"><bk><rc t=\"1\" v=\"0\"/></bk></cellMetadata></metadata>").utf8)
    }

    /// 原来的部件里加一条，返回新内容和它的编号（从 1 数起）。拆不开返回 nil。
    static func appending(to data: Data) -> (data: Data, index: Int)? {
        guard var document = XMLFragments(data), document.prefix.isEmpty else { return nil }
        let order = ["metadataTypes", "metadataStrings", "mdxMetadata", "futureMetadata", "cellMetadata", "valueMetadata", "extLst"]
        func items(_ raw: String?) -> [XMLFragments.Child] { raw.flatMap { XMLFragments(Data($0.utf8)) }?.children ?? [] }
        let types = items(document.child("metadataTypes")?.raw)
        var typeIndex = types.firstIndex { XMLFragments.attribute("name", in: $0.raw) == MetadataPart.typeName }.map { $0 + 1 }
        if typeIndex == nil {
            guard let raw = XMLFragments.appending([type], to: document.child("metadataTypes")?.raw, name: "metadataTypes") else { return nil }
            document.set("metadataTypes", raw: raw, order: order)
            typeIndex = types.count + 1
        }
        // futureMetadata 每一类一个元素，按名字找自己那个。
        let position = document.children.firstIndex {
            $0.name == "futureMetadata" && XMLFragments.attribute("name", in: $0.raw) == MetadataPart.typeName
        }
        let existing = position.map { document.children[$0].raw }
        let value = items(existing).count
        if let position {
            guard let raw = XMLFragments.appending([block], to: existing, name: "futureMetadata") else { return nil }
            document.children[position].raw = raw
        } else {
            let after = document.children.lastIndex { (order.firstIndex(of: $0.name) ?? order.count) <= 3 }.map { $0 + 1 } ?? 0
            document.children.insert(.init(name: "futureMetadata", raw: "<futureMetadata name=\"XLDAPR\" count=\"1\">\(block)</futureMetadata>"),
                                     at: after)
        }
        let cells = document.child("cellMetadata")?.raw
        let index = items(cells).count + 1
        guard let typeIndex, let raw = XMLFragments.appending(["<bk><rc t=\"\(typeIndex)\" v=\"\(value)\"/></bk>"], to: cells, name: "cellMetadata")
        else { return nil }
        document.set("cellMetadata", raw: raw, order: order)
        return (document.serialized(), index)
    }
}
