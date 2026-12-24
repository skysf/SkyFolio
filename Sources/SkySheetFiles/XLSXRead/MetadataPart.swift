import Foundation
import SkyOPC

/// `xl/metadata.xml`：格子上的 `cm="1"` 指着这里第几条。我们只关心哪几条的意思是「动态数组」；
/// 别的（图片、数据类型）保存时原样留着。
final class MetadataPart: XMLScanHandler {
    static let dynamicArrayNamespace = "http://schemas.microsoft.com/office/spreadsheetml/2017/dynamicarray"
    static let typeName = "XLDAPR"

    var otherNamespaces: Set<String> { [Self.dynamicArrayNamespace] }
    var readsExtensions: Bool { true }

    private var types: [String] = []
    /// 动态数组那一类的每一条是不是真的「动态」。
    private var dynamic: [Bool] = []
    private var section = ""
    private var futureType = ""
    /// 每条 cellMetadata 指着的（第几类，第几条）。
    private var records: [[(type: Int, value: Int)]] = []

    func start(_ element: String, attributes: [String: String]) {
        switch element {
        case "metadataType": types.append(attributes["name"] ?? "")
        case "futureMetadata":
            section = element
            futureType = attributes["name"] ?? ""
        case "cellMetadata", "valueMetadata": section = element
        case "bk":
            if section == "futureMetadata", futureType == Self.typeName { dynamic.append(false) }
            if section == "cellMetadata" { records.append([]) }
        case "dynamicArrayProperties":
            if section == "futureMetadata", futureType == Self.typeName, !dynamic.isEmpty {
                dynamic[dynamic.count - 1] = ["1", "true"].contains(attributes["fDynamic"] ?? "")
            }
        case "rc":
            if section == "cellMetadata", !records.isEmpty, let type = attributes["t"].flatMap({ Int($0) }),
               let value = attributes["v"].flatMap({ Int($0) }) {
                records[records.count - 1].append((type, value))
            }
        default: break
        }
    }

    func end(_ element: String, text: String) {
        if ["futureMetadata", "cellMetadata", "valueMetadata"].contains(element) { section = "" }
    }

    /// 哪些 `cm`（从 1 数起）是动态数组。
    var dynamicArrays: Set<Int> {
        Set(records.enumerated().filter { _, record in
            record.contains { types.indices.contains($0.type - 1) && types[$0.type - 1] == Self.typeName
                && dynamic.indices.contains($0.value) && dynamic[$0.value] }
        }.map { $0.offset + 1 })
    }

    static func dynamicArrays(in data: Data, part: String) -> Set<Int> {
        let handler = MetadataPart()
        guard (try? XMLScanner.scan(data, part: part, handler: handler)) != nil else { return [] }
        return handler.dynamicArrays
    }
}
