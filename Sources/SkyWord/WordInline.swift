import Foundation
import SkyDocs

extension WordDocumentReader {
    func inlineChildren(_ node: WordElement, block: String, story: Story) throws -> Text {
        var text = Text()
        for child in node.children { text.append(try inline(child, block: block, story: story)) }
        return text
    }

    private func inline(_ node: WordElement, block: String, story: Story) throws -> Text {
        if WordNamespaces.math.contains(node.namespace) { return Text(unsupported("Word equation")) }
        guard node.isWord else { return Text() }
        if let change = Self.change(for: node.name) {
            let removed = node.name == "del" || node.name == "moveFrom"
            annotations.revision(change, node: node, text: node.literalText(accepted: !removed), block: block)
            if removed {
                commentsInsideRemoved(node, block: block, story: story)
                return Text()
            }
            return try inlineChildren(node, block: block, story: story)
        }
        switch node.name {
        case "t": return Text(node.text)
        case "tab", "ptab": return Text("\t")
        case "cr": return Text("\n")
        case "br":
            return Text(node["type"] == "page" ? "\n[Page break]\n" : "\n")
        case "lastRenderedPageBreak": return Text()
        case "noBreakHyphen": return Text("‑")
        case "softHyphen": return Text("\u{00AD}")
        case "sym": return Text(symbol(node))
        case "pPr", "rPr", "instrText", "delText", "delInstrText", "fldChar", "footnoteRef", "endnoteRef":
            return Text()
        case "r":
            var value = try inlineChildren(node, block: block, story: story)
            let properties = node.child("rPr")
            if let revision = properties?.child("rPrChange") {
                annotations.revision("run_format", node: revision, text: value.plain, block: block)
            }
            if !value.plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if Self.enabled(properties?.child("b")) { value.markdown = "**\(value.markdown)**" }
                if Self.enabled(properties?.child("i")) { value.markdown = "_\(value.markdown)_" }
                if Self.enabled(properties?.child("strike")) { value.markdown = "~~\(value.markdown)~~" }
            }
            return value
        case "hyperlink":
            var value = try inlineChildren(node, block: block, story: story)
            let destination = node.attributes["r:id"].flatMap { story.links[$0]?.target } ?? node["anchor"].map { "#" + $0 }
            if let destination, !value.plain.isEmpty {
                let escaped = destination.replacingOccurrences(of: ">", with: "%3E").replacingOccurrences(of: "\n", with: "%0A")
                let scheme = URLComponents(string: destination)?.scheme?.lowercased()
                if destination.hasPrefix("#") || scheme.map({ ["http", "https", "mailto"].contains($0) }) == true {
                    value.markdown = "[\(value.markdown)](<\(escaped)>)"
                } else {
                    value.markdown += " [Link: \(escaped)]"
                }
            }
            return value
        case "footnoteReference", "endnoteReference":
            guard let raw = node["id"] else { return Text() }
            let kind: DocumentAnnotation.Kind = node.name == "footnoteReference" ? .footnotes : .endnotes
            let id = annotations.anchor(raw, kind: kind, block: block)
            var value = Text()
            value.markdown = "[^\(id)]"
            return value
        case "commentRangeStart", "commentRangeEnd", "commentReference":
            applyCommentMarkup(node, block: block, story: story)
            return Text()
        case "drawing", "pict", "object":
            return try drawing(node, block: block, story: story)
        case "sdt":
            guard let content = node.child("sdtContent") else { return Text() }
            return try inlineChildren(content, block: block, story: story)
        case "sdtPr", "sdtEndPr", "customXmlPr":
            return Text()
        case "altChunk": return Text(unsupported("embedded external or alternate content"))
        default:
            return try inlineChildren(node, block: block, story: story)
        }
    }

    func applyCommentMarkup(_ node: WordElement, block: String?, story: Story) {
        guard let id = node["id"] else { return }
        if let block { annotations.anchor(id, kind: .comments, block: block) }
        if node.name == "commentRangeStart" { story.activeComments.insert(id) }
        if node.name == "commentRangeEnd" { story.activeComments.remove(id) }
    }

    func commentsInsideRemoved(_ node: WordElement, block: String?, story: Story) {
        for child in node.children where child.isWord {
            if ["commentRangeStart", "commentRangeEnd", "commentReference"].contains(child.name) {
                applyCommentMarkup(child, block: block, story: story)
            } else {
                commentsInsideRemoved(child, block: block, story: story)
            }
        }
    }

    private func drawing(_ node: WordElement, block: String, story: Story) throws -> Text {
        var boxes: [String] = []
        try node.forEachDescendant(where: { $0.isWord && $0.name == "txbxContent" }) {
            boxes.append(try cellText($0, block: block, story: story))
        }
        if !boxes.isEmpty { return Text(boxes.joined(separator: "\n")) }
        if node.name == "object" { return Text(unsupported("embedded object")) }
        if let data = node.firstDescendant(where: { $0.name == "graphicData" })?.attributes["uri"] {
            if data.hasSuffix("/chart") { return Text(unsupported("chart")) }
            if data.hasSuffix("/diagram") { return Text(unsupported("SmartArt")) }
            if !data.hasSuffix("/picture") { return Text(unsupported("drawing")) }
        }
        func altText(_ properties: WordElement) -> String? {
            ["descr", "title", "o:title"].lazy.compactMap {
                properties.attributes[$0]?.trimmingCharacters(in: .whitespacesAndNewlines)
            }.first { !$0.isEmpty }
        }
        let labels = ["docPr", "cNvPr", "imagedata"]
        let described = node.firstDescendant { labels.contains($0.name) && altText($0) != nil }
        let alt = described.flatMap(altText) ?? ""
        if node.name == "pict", described == nil, node.firstDescendant(where: { labels.contains($0.name) }) == nil {
            return Text(unsupported("legacy drawing"))
        }
        let slot = reserve(.image, for: node)
        let id = builder.id(at: slot)
        let description = alt.isEmpty ? "[Image \(id)]" : "[Image \(id): \(alt)]"
        builder.fill(slot, text: description)
        return Text(description)
    }

    private func symbol(_ node: WordElement) -> String {
        guard let value = node["char"].flatMap({ UInt32($0, radix: 16) }) else { return unsupported("Word symbol") }
        if (0xF000...0xF0FF).contains(value) {
            if let known = [0xF0B7: "•", 0xF0A7: "▪", 0xF0FC: "✓", 0xF0FE: "☑", 0xF0D8: "➢"][Int(value)] { return known }
            return unsupported("legacy symbol font")
        }
        return Unicode.Scalar(value).map(String.init) ?? unsupported("Word symbol")
    }

    static func enabled(_ element: WordElement?) -> Bool {
        guard let element else { return false }
        return WordElement.onOff(element.val ?? "1")
    }
}
