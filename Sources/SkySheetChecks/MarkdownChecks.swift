import Foundation
import SkyDocs
import SkyMarkdown

@MainActor
func markdownChecks() {
    group("markdown: shared fixtures, blocks and safe HTML") {
        let url = fixtureURL("Documents/Preview.md")
        let bytes = try Data(contentsOf: url)
        let content = try MarkdownReader.read(bytes)
        let model = content.model
        checkEqual(model.title, "Harbor Ledger")
        checkEqual(model.blocks[0].kind, .metadata)
        checkEqual(model.blocks.first { $0.level == 1 }?.lines, 6...6)
        checkEqual(model.blocks.first { $0.kind == .code }?.markdown, "```text\nnorth -> east\n```")
        checkEqual(model.blocks.first { $0.id == "t1" }?.table?.rows, [["Station", "Depth"], ["Beacon", "4"], ["Gate", "2"]])
        checkEqual(model.annotations.first?.text, "Synthetic signal notes.")
        check(model.annotations.first?.anchors.isEmpty == false, "footnote has a reference block")
        for output in ["<strong>bright</strong>", "<del>closed</del>", "checked", "<blockquote>", "class=\"align-right\"",
                       "href=\"#harbor-ledger\"", "footnote-f1", "&lt;img", "class=\"image-placeholder\""] {
            check(content.bodyHTML.contains(output), "HTML contains \(output)")
        }
        check(!content.bodyHTML.contains("<img src=\"https:"), "remote images never load in the preview")
        checkEqual(try Data(contentsOf: url), bytes, "original Markdown bytes")
        let second = fixtureURL("Documents/FieldNotes.markdown")
        let previous = try Data(contentsOf: second)
        let notes = try MarkdownReader.read(previous)
        check(notes.model.blocks.contains { $0.text.contains("港口补记") }, "UTF-16 with BOM and CRLF")
        checkEqual(notes.images["i1"], "Signal.png")
        checkEqual(try Data(contentsOf: second), previous, "original .markdown bytes")
        checkEqual(DocumentKind(url: url), .markdown)
        checkEqual(DocumentKind(url: second), .markdown)
    }

    group("markdown: input boundaries and encodings") {
        check(try MarkdownReader.read(Data()).model.blocks.isEmpty, "empty input")
        checkEqual(try MarkdownReader.read(Data([0xef, 0xbb, 0xbf] + Array("# BOM".utf8))).model.title, "BOM")
        checkEqual(try MarkdownReader.read(Data([35, 32, 0xd6, 0xd0, 0xce, 0xc4])).model.title, "中文")
        let input = "Title\r\n=====\r\n\r\n* broken [link(\u{0000}\r\n\r\n```swift\r\n"
        let loaded = try MarkdownReader.read(Data(input.utf8))
        checkEqual(loaded.model.blocks.first?.lines, 1...2)
        check(loaded.bodyHTML.contains("�"), "null character replaced for display")
        let reference = try MarkdownReader.read(Data("A[^a] B[^b].\n\n[^a]: A[^c].\n[^b]: B.\n[^c]: C.".utf8))
        checkEqual(reference.model.annotations.count, 3, "footnote referencing another footnote")
        do {
            _ = try MarkdownReader.read(Data(count: MarkdownReader.byteLimit + 1))
            fail("accepted data larger than the preview limit")
        } catch DocumentReadError.tooLarge {}
    }

    group("document registration matches desktop and mobile bundles") {
        for relative in ["packaging/Info.plist", "Mobile/App/Info.plist"] {
            let data = try Data(contentsOf: repositoryRoot.appendingPathComponent(relative))
            let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            let types = info?["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
            for kind in DocumentKind.allCases {
                for identifier in kind.contentTypes {
                    let entry = types.first { ($0["LSItemContentTypes"] as? [String])?.contains(identifier) == true }
                    let editor = kind.isWorkbook || (kind == .markdown && relative == "packaging/Info.plist")
                    checkEqual(entry?["CFBundleTypeRole"] as? String, editor ? "Editor" : "Viewer", "\(relative): \(identifier)")
                    checkEqual(entry?["LSHandlerRank"] as? String, "Alternate", "\(relative): \(identifier)")
                }
            }
        }
    }
}
