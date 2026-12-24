import AppKit
import SkyDocs
import SkyRichText
import SkySheetMCPKit
import SkySlides

/// AI 经 MCP 读、改 PPT：和 Word 一套规矩，多出整页、形状和备注。
@MainActor
func slideAIChecks() async {
    Checks.currentGroup = "slides and AI"
    do {
        let root = try makeTemporaryDirectory()
        let url = root.appendingPathComponent("Deck.pptx")
        let original = try BlankPresentation.data(markdown: "# Plan\n\nfor 2027\n\n## Goals\n- grow **30**\n- hire\n\n## Costs\n| Item | Cost |\n|---|---|\n| Desk | 100 |")
        try original.write(to: url)
        func call(_ tool: MCPToolName, _ arguments: JSONValue = [:], error: Bool = false, line: UInt = #line) async -> JSONValue {
            let response = await AIToolRouter.shared.handle(.init(tool: tool.rawValue, arguments: arguments, client: "check"))
            let text = response["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
            checkEqual(response["isError"]?.boolValue, error, "\(tool.rawValue): \(text)", line: line)
            return (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .string(text)
        }
        func edit(_ edits: [JSONValue], error: Bool = false, line: UInt = #line) async -> JSONValue {
            await call(.editDocument, ["document": "Deck.pptx", "edits": .array(edits)], error: error, line: line)
        }
        let opened = await call(.openFile, ["path": .string(url.path)])
        checkEqual(opened["editable"]?.boolValue, true)
        checkEqual(opened["kind"]?.stringValue, "pptx")
        guard let document = AIDocumentTools.current as? SlideDocument, let content = document.slides else { return fail("Deck did not open") }
        let session = content.session
        defer { document.close() }
        func outline() -> [String] { (try? session.model().blocks.map(\.text)) ?? [] }

        let described = await call(.describeDocument, ["document": "Deck.pptx"])
        checkEqual(described["outline"]?.arrayValue?.compactMap { $0["title"]?.stringValue }, ["Slide 1: Plan", "Plan", "Slide 2: Goals", "Goals", "Slide 3: Costs", "Costs"])
        checkEqual(described["slide_size"]?["width"], 960)
        checkEqual(described["slides"], 3)
        let read = await call(.readDocument, ["document": "Deck.pptx", "section": "s2", "include": ["layout", "notes"]])
        checkEqual(read["blocks"]?.arrayValue?.compactMap { $0["id"]?.stringValue }, ["s2", "b3", "b4", "b5"], "a slide is a section")
        check(read["blocks"]?.arrayValue?.last?["shape"]?.stringValue?.hasPrefix("x4 body") == true, "says which shape: \(read)")
        checkEqual(read["layout"]?.arrayValue?.first?["shapes"]?.arrayValue?.compactMap { $0["shape"]?.stringValue }, ["x3", "x4"], "and where they are")
        check((read["layout"]?.arrayValue?.first?["shapes"]?.arrayValue?.last?["width"]?.doubleValue ?? 0) > 800, "in points")
        checkEqual(document.readBlocks.contains("b4"), true)

        let applied = await edit([
            ["op": "replace_text", "block": "b4", "expect": "• grow **30**", "find": "30", "text": "45%"],
            ["op": "replace", "block": "b5", "expect": "• hire", "text": "- hire *two*"],
            ["op": "insert_after", "block": "b5", "expect": "• hire", "text": "- train"],
            ["op": "set_cell", "block": "t1", "row": 1, "column": 1, "expect": "100", "text": "120"],
            ["op": "insert_row", "block": "t1", "row": 1, "cells": ["Lamp", "20"]],
            ["op": "set_notes", "block": "s2", "text": "Mention the budget."],
            ["op": "insert_after", "block": "s2", "text": "## Risks\n\n- late\n\n## Team\n\nEveryone"],
            ["op": "append", "text": "# Thanks"],
        ])
        checkEqual(outline(), ["Slide 1: Plan", "Plan", "for 2027", "Slide 2: Goals", "Goals", "• grow 45%", "• hire two", "• train", "Slide 3: Risks", "Risks", "• late",
                               "Slide 4: Team", "Team", "Everyone", "Slide 5: Costs", "Costs", "Item | Cost\nDesk | 120\nLamp | 20", "Slide 6: Thanks", "Thanks"])
        checkEqual(try session.model().blocks.first { $0.id == "b4" }?.markdown, "• grow **45%**", "small edits keep the format")
        checkEqual(session.file.notesText(of: session.file.slides[1].id), "Mention the budget.")
        checkEqual(applied["change_count"], 8)
        checkEqual(document.tab?.mode, .edit, "the change is on view")
        check(content.marks.count >= 5, "and marked")
        document.saving?.flush()
        checkEqual(try SlideFile(Data(contentsOf: url)).slides.count, 6, "saved")

        let notes = await call(.readDocument, ["document": "Deck.pptx", "section": "s2", "include": ["notes"]])
        checkEqual(notes["annotations"]?.arrayValue?.first?["text"]?.stringValue, "Mention the budget.")
        _ = await edit([["op": "set_notes", "block": "s2", "text": "x"]], error: true)
        _ = await edit([
            ["op": "place", "block": "x4", "x": 100, "y": 200, "width": 400],
            ["op": "add_text_box", "block": "s1", "text": "**Draft**", "x": 700, "y": 20, "width": 200, "height": 40],
            ["op": "move_slide", "block": "s3", "after": "s1"],
            ["op": "duplicate_slide", "block": "s1"],
            ["op": "hide_slide", "block": "s2"],
            ["op": "set_notes", "block": "s2", "expect": "Mention the budget.", "text": ""],
            ["op": "format", "block": "b3", "expect": "Goals", "color": "#C00000", "align": "center"],
        ])
        checkEqual(try session.model().blocks.filter { $0.kind == .slide }.map(\.text), ["Slide 1: Plan", "Slide 2: Costs", "Slide 3: Plan", "Slide 4: Goals (hidden)", "Slide 5: Risks", "Slide 6: Team", "Slide 7: Thanks"].sorted { $0 < $1 })
        let body = session.names.element(named: "x4").flatMap { session.file.frame(of: $0) }
        checkEqual([body?.x, body?.y, body?.width], [100, 200, 400])
        check(outline().contains("Draft"), "a new text box")
        checkEqual(session.file.notesText(of: session.names.element(named: "s2")!), "")

        for (bad, reason) in [
            (["op": "delete", "block": "s1", "expect": "Slide 9"], "changed since you read"),
            (["op": "replace", "block": "s1", "expect": "Slide 1: Plan", "text": "x"], "doesn't work on a slide"),
            (["op": "place", "block": "s1", "x": 1], "doesn't work on a slide"),
            (["op": "place", "block": "x4"], "needs x, y"),
            (["op": "move_slide", "block": "b3"], "needs a slide id"),
            (["op": "move_slide", "block": "s1", "after": "s1"], "another slide"),
            (["op": "replace", "block": "x4", "expect": "", "text": "x"], "whole shape"),
            (["op": "add_text_box", "block": "s99", "text": "x"], "No block"),
            (["op": "format", "block": "b3", "expect": "Goals", "style": "heading1"], "can’t change this part"),
        ] as [(JSONValue, String)] {
            let answer = await edit([bad], error: true)
            check(answer.stringValue?.contains(reason) == true, "\(reason): \(answer)")
        }
        /// 整页的指纹。
        func fingerprint(_ slide: String) async -> JSONValue {
            await call(.readDocument, ["document": "Deck.pptx", "section": .string(slide)])["blocks"]?.arrayValue?.first?["fingerprint"] ?? .null
        }
        let old = await fingerprint("s2")
        let titleOnly = await edit([["op": "delete", "block": "s2", "expect": .string(try session.model().blocks.first { $0.id == "s2" }?.text ?? "")]], error: true)
        check(titleOnly.stringValue?.contains("covers everything on the slide") == true, "the title alone is not enough: \(titleOnly)")
        for inside in [["op": "hide_slide", "block": "s2", "hidden": false], ["op": "replace_text", "block": "b3", "expect": "Goals", "find": "Goals", "text": "x"], ["op": "set_notes", "block": "s2", "text": "x"]] as [JSONValue] {
            let both = await edit([["op": "delete", "block": "s2", "expect": old], inside], error: true)
            check(both.stringValue?.contains("touch the same place") == true, "\(both)")
        }
        let emptied = await edit([["op": "set_notes", "block": "s2", "expect": "Mention the budget.", "text": "x"]], error: true)
        check(emptied.stringValue?.contains("changed since you read") == true, "notes the user has cleared: \(emptied)")
        let overlap = await edit([["op": "move_slide", "block": "s2"], ["op": "delete", "block": "s2", "expect": old]], error: true)
        check(overlap.stringValue?.contains("touch the same place") == true, "\(overlap)")

        // 删形状要对得上里面的字；删一页要对得上它的标题。
        let team = try session.model().blocks.first { $0.text.hasSuffix(": Team") }!
        _ = await edit([["op": "delete", "block": "x4", "expect": "grow 45%\nhire two\ntrain"], ["op": "delete", "block": .string(team.id), "expect": await fingerprint(team.id)]])
        check(!outline().contains("• train") && !outline().contains("Everyone"), "both are gone")
        _ = await call(.undo, ["document": "Deck.pptx"])
        check(outline().contains("• train") && outline().contains("Everyone"), "one step back")
        _ = await call(.undo, ["document": "Deck.pptx", "round": true])
        checkEqual(outline(), ["Slide 1: Plan", "Plan", "for 2027", "Slide 2: Goals", "Goals", "• grow 30", "• hire", "Slide 3: Costs", "Costs", "Item | Cost\nDesk | 100"], "the whole round")
        document.saving?.flush()
        checkEqual(try Data(contentsOf: url), original, "back to the original bytes")

        // 图表这类画不出来的，也能挪、能删；组里的一块单独挪不动。
        let odd = root.appendingPathComponent("Odd.pptx")
        try rewriting(original, "ppt/slides/slide2.xml", "</p:spTree>", with: """
            <p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id="40" name="Chart 1"/><p:cNvGraphicFramePr/><p:nvPr/></p:nvGraphicFramePr><p:xfrm><a:off x="0" y="0"/><a:ext cx="1270000" cy="1270000"/></p:xfrm>\
            <a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/chart"/></a:graphic></p:graphicFrame>\
            <p:grpSp><p:nvGrpSpPr><p:cNvPr id="41" name="Group"/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="1270000" cy="1270000"/><a:chOff x="0" y="0"/><a:chExt cx="1270000" cy="1270000"/></a:xfrm></p:grpSpPr>\
            <p:sp><p:nvSpPr><p:cNvPr id="42" name="Inner"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr><p:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="9" cy="9"/></a:xfrm></p:spPr><p:txBody><a:bodyPr/><a:p><a:r><a:t>inner</a:t></a:r></a:p></p:txBody></p:sp></p:grpSp></p:spTree>
            """).write(to: odd)
        _ = await call(.openFile, ["path": .string(odd.path)])
        let blocks = await call(.readDocument, ["document": "Odd.pptx", "section": "s2"])["blocks"]?.arrayValue ?? []
        guard let chart = blocks.first(where: { $0["text"]?.stringValue == "[Chart: Chart 1]" })?["id"], let inner = blocks.first(where: { $0["text"]?.stringValue == "inner" })?["id"] else { return fail("no chart: \(blocks)") }
        func editOdd(_ edits: [JSONValue], error: Bool = false) async -> JSONValue { await call(.editDocument, ["document": "Odd.pptx", "edits": .array(edits)], error: error) }
        let group = await editOdd([["op": "place", "block": inner, "x": 5]], error: true)
        check(group.stringValue?.contains("part of a group") == true, "\(group)")
        _ = await editOdd([["op": "place", "block": chart, "x": 50]])
        _ = await editOdd([["op": "delete", "block": chart, "expect": "[Chart: Chart 1]"]])
        let left = await call(.readDocument, ["document": "Odd.pptx", "section": "s2"])["blocks"]?.arrayValue ?? []
        check(!left.contains { $0["text"]?.stringValue == "[Chart: Chart 1]" }, "the chart is gone")
        for case let other as SlideDocument in AIDocumentTools.open where other.fileURL == odd { other.close() }

        // 用户插进来改过：整轮不许撤。
        _ = await edit([["op": "append", "text": "# AI page"]])
        session.act { try $0.setHidden($0.slides[0].id, true); return EditOutcome("Hide Slide") }
        checkEqual(document.tab?.canUndoRound, false)
        let protected = await call(.undo, ["document": "Deck.pptx", "round": true], error: true)
        check(protected.stringValue?.contains("user edited") == true, "protected")

        // 用户在这一页上又写了东西：旧的指纹不管用了。
        let before = await fingerprint("s2")
        session.act { try $0.setNotes(of: $0.slides[1].id, to: "mine"); return EditOutcome("Notes") }
        let stale = await edit([["op": "delete", "block": "s2", "expect": before]], error: true)
        check(stale.stringValue?.contains("changed since you read") == true, "\(stale)")
        _ = await edit([["op": "set_notes", "block": "s2", "expect": "older", "text": "x"]], error: true)

        let found = await call(.findInDocument, ["document": "Deck.pptx", "query": "desk"])
        checkEqual(found["matches"]?.arrayValue?.first?["block"]?.stringValue, "t1")
        let pointed = await call(.show, ["document": "Deck.pptx", "block": "s3"])
        checkEqual(pointed["navigation_available"]?.boolValue, true)
    } catch { fail("unexpected \(error)") }
}
