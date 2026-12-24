import SkyFolioTheme
import SkySlides
import SkyWord
import SwiftUI

/// Word、PPT 的工具栏。放不下就左右滑，不挤也不换行；触屏上每个按钮至少 44 点见方。
struct OfficeEditorBar<File: OfficeFile>: View {
    let editor: OfficeEditor<File>
    let chooseImage: () -> Void
    @State private var linkText = ""
    @State private var askingLink = false

    #if os(iOS)
    private static var target: CGFloat { 44 }
    private static var icon: Font { .system(size: 18) }
    #else
    private static var target: CGFloat { 28 }
    private static var icon: Font { .system(size: 14) }
    #endif

    private var session: EditSession<File> { editor.session }
    private var word: WordEditor? { editor as? WordEditor }
    private var slides: SlideEditor? { editor as? SlideEditor }
    /// 有字可改：光标在字里，或者选中了一个形状。
    private var hasText: Bool { session.selection != nil || session.object != nil }
    private var format: RichFormat { session.format }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                button("arrow.uturn.backward", String(localized: "Undo"), id: "word-undo") { session.undo() }.disabled(session.undoTitle == nil)
                button("arrow.uturn.forward", String(localized: "Redo"), id: "word-redo") { session.redo() }.disabled(session.redoTitle == nil)
                divider
                if let slides { slideMenu(slides) }
                if let word { styleMenu(word) }
                Group { textButtons }.disabled(!hasText)
                divider
                insertMenu
                if format.isInTable { tableMenu }
                if let slides, let object = slides.session.object { objectMenu(slides, object) }
            }
            .padding(.horizontal, 8)
        }
        .frame(height: Self.target + 8)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .foregroundStyle(FolioTheme.ink.color)
        .background(FolioTheme.header.color)
        .disabled(!session.canEdit || session.isComposing)
        .alert(String(localized: "Link"), isPresented: $askingLink) {
            TextField(String(localized: "https://example.com"), text: $linkText)
            Button(String(localized: "OK")) { setLink() }
            if format.link != nil { Button(String(localized: "Remove Link"), role: .destructive) { linkText = ""; setLink() } }
            Button(String(localized: "Cancel"), role: .cancel) {}
        }
    }

    @ViewBuilder private var textButtons: some View {
                sizeMenu
                divider
                toggle("bold", String(localized: "Bold"), isOn: format.bold, id: "word-bold") { session.toggle(.bold(!format.bold)) }
                toggle("italic", String(localized: "Italic"), isOn: format.italic, id: "word-italic") { session.toggle(.italic(!format.italic)) }
                toggle("underline", String(localized: "Underline"), isOn: format.underline, id: "word-underline") { session.toggle(.underline(!format.underline)) }
                toggle("strikethrough", String(localized: "Strikethrough"), isOn: format.strike, id: "word-strike") { session.toggle(.strike(!format.strike)) }
                colorMenu
                divider
                toggle("list.bullet", String(localized: "Bulleted List"), isOn: format.list == .bullet, id: "word-bullets") { setList(.bullet) }
                toggle("list.number", String(localized: "Numbered List"), isOn: format.list == .numbered, id: "word-numbers") { setList(.numbered) }
                button("decrease.indent", String(localized: "Decrease Indent"), id: "word-outdent") { indent(-1) }
                button("increase.indent", String(localized: "Increase Indent"), id: "word-indent") { indent(1) }
                alignMenu
    }

    // MARK: - 零件

    private var divider: some View {
        FolioTheme.rule.color.frame(width: 0.5, height: Self.target * 0.6).padding(.horizontal, 5)
    }

    private func button(_ symbol: String, _ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(Self.icon).frame(width: Self.target, height: Self.target).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .help(title)
            .accessibilityLabel(title)
            .accessibilityIdentifier(id)
    }

    private func toggle(_ symbol: String, _ title: String, isOn: Bool, id: String, action: @escaping () -> Void) -> some View {
        button(symbol, title, id: id, action: action)
            .background(isOn ? FolioTheme.peach.color : .clear, in: RoundedRectangle(cornerRadius: 6))
            .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func menu(_ symbol: String, _ title: String, id: String, @ViewBuilder content: () -> some View) -> some View {
        Menu(content: content) { Image(systemName: symbol).font(Self.icon).frame(minWidth: Self.target, minHeight: Self.target) }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .fixedSize()
            .help(title)
            .accessibilityLabel(title)
            .accessibilityIdentifier(id)
    }

    private func styleMenu(_ editor: WordEditor) -> some View {
        let session = editor.session
        func setStyle(_ style: String?) { session.edit(String(localized: "Style")) { try $0.setStyle($1, style); return $1 } }
        return Menu {
            Button(String(localized: "Body Text")) { setStyle(nil) }
            ForEach(1...4, id: \.self) { level in
                Button(String(localized: "Heading \(level)")) { session.edit(String(localized: "Style")) { try $0.setStyle($1, $0.headingStyle(level)); return $1 } }
            }
            let others = session.file.styleChoices.filter { choice in !choice.name.lowercased().hasPrefix("heading") && choice.name != "Normal" }
            if !others.isEmpty {
                Divider()
                ForEach(others, id: \.id) { choice in Button(choice.name) { setStyle(choice.id) } }
            }
        } label: {
            Text(format.heading.map { String(localized: "Heading \($0)") } ?? (format.styleName.isEmpty || format.styleName == "Normal" ? String(localized: "Body Text") : format.styleName))
                .font(.callout).lineLimit(1).frame(minWidth: 74, maxWidth: 130, minHeight: Self.target, alignment: .leading)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .fixedSize()
        .help(String(localized: "Paragraph Style"))
        .accessibilityIdentifier("word-style")
    }

    private var sizeMenu: some View {
        Menu {
            ForEach([8, 9, 10, 10.5, 11, 12, 14, 16, 18, 20, 22, 24, 28, 32, 36, 48, 72], id: \.self) { size in
                Button(Self.points(size)) { session.toggle(.size(size)) }
            }
        } label: {
            Text(format.size.map(Self.points) ?? "–").font(.callout.monospacedDigit()).frame(minWidth: 30, minHeight: Self.target)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .fixedSize()
        .help(String(localized: "Font Size"))
        .accessibilityIdentifier("word-size")
    }

    private static func points(_ size: Double) -> String { size == size.rounded() ? String(Int(size)) : String(size) }

    private var colorMenu: some View {
        menu("paintpalette", String(localized: "Color"), id: "word-color") {
            Section(String(localized: "Text Color")) {
                Button(String(localized: "Automatic")) { session.toggle(.color(nil)) }
                ForEach([("C00000", String(localized: "Red")), ("ED7D31", String(localized: "Orange")), ("00803C", String(localized: "Green")),
                         ("0563C1", String(localized: "Blue")), ("7030A0", String(localized: "Purple")), ("7F7F7F", String(localized: "Gray"))], id: \.0) { color, name in
                    Button(name) { session.toggle(.color(color)) }
                }
            }
            Section(String(localized: "Highlight")) {
                Button(String(localized: "None")) { session.toggle(.highlight(nil)) }
                ForEach([("yellow", String(localized: "Yellow")), ("green", String(localized: "Green")), ("cyan", String(localized: "Cyan")), ("magenta", String(localized: "Pink")),
                         ("lightGray", String(localized: "Gray"))], id: \.0) { color, name in
                    Button(name) { session.toggle(.highlight(color)) }
                }
            }
            Divider()
            Button(String(localized: "Clear Formatting")) { session.toggle(.plain) }
        }
    }

    private var alignMenu: some View {
        let symbols = ["left": "text.alignleft", "center": "text.aligncenter", "right": "text.alignright", "both": "text.justify"]
        return menu(symbols[format.align] ?? "text.alignleft", String(localized: "Alignment"), id: "word-align") {
            Button(String(localized: "Align Left"), systemImage: "text.alignleft") { align("left") }
            Button(String(localized: "Center"), systemImage: "text.aligncenter") { align("center") }
            Button(String(localized: "Align Right"), systemImage: "text.alignright") { align("right") }
            Button(String(localized: "Justify"), systemImage: "text.justify") { align("both") }
        }
    }

    private var insertMenu: some View {
        menu("plus", String(localized: "Insert"), id: "word-insert") {
            if let slides {
                Button(String(localized: "Text Box"), systemImage: "character.textbox") {
                    act(slides, String(localized: "Insert Text Box")) { RichSelection(at: RichPoint(paragraph: try $0.addTextBox(to: $1), offset: 0)) }
                }
            }
            Button(String(localized: "Picture…"), systemImage: "photo", action: chooseImage)
            Menu(String(localized: "Table")) {
                ForEach([(2, 2), (3, 3), (4, 3), (4, 4), (6, 5)], id: \.0.description) { rows, columns in
                    Button(String(localized: "\(rows) rows, \(columns) columns")) { insertTable(rows, columns) }
                }
            }
            Button(String(localized: "Link…"), systemImage: "link") { linkText = format.link ?? ""; askingLink = true }.disabled(!format.hasSelection)
            if let link = format.link { Button(String(localized: "Open Link"), systemImage: "safari") { session.onOpenLink?(link) } }
            if let word {
                Button(String(localized: "Page Break"), systemImage: "rectangle.split.1x2") {
                    word.session.edit(String(localized: "Insert Page Break")) { _ = try $0.insertBlocks([.pageBreak], after: $1.end.paragraph); return $1 }
                }
            }
            if let slides {
                Button(String(localized: "Speaker Notes"), systemImage: "note.text") {
                    act(slides, String(localized: "Add Notes")) { RichSelection(at: RichPoint(paragraph: try $0.openNotes(of: $1), offset: 0)) }
                }
            }
        }
    }

    private func insertTable(_ rows: Int, _ columns: Int) {
        word?.session.edit(String(localized: "Insert Table")) { RichSelection(at: try $0.insertTable(rows: rows, columns: columns, at: $1.end.paragraph)) }
        guard let slides else { return }
        act(slides, String(localized: "Insert Table")) { file, slide in
            let table = try file.addTable(Array(repeating: Array(repeating: [], count: columns), count: rows), to: slide)
            return file.cellParagraphs(in: table, row: 0, column: 0)?.first.map { RichSelection(at: RichPoint(paragraph: $0, offset: 0)) }
        }
    }

    // MARK: - PPT 的页和形状

    /// 在用户正看着的那一页上做一件事。
    private func act(_ editor: SlideEditor, _ title: String, _ edit: (inout SlideFile, Int) throws -> RichSelection?) {
        guard let slide = editor.session.section ?? editor.session.file.slides.first?.id else { return }
        editor.session.act { EditOutcome(title, selection: try edit(&$0, slide)) }
    }

    private func slideMenu(_ editor: SlideEditor) -> some View {
        let file = editor.session.file, slides = file.slides
        let index = slides.firstIndex { $0.id == editor.session.section } ?? 0
        func move(_ steps: Int) {
            act(editor, String(localized: "Move Slide")) { try $0.moveSlide($1, to: index + steps); return nil }
            if slides.indices.contains(index) { editor.page.show(slides[index].id, at: "nearest") }
        }
        return Menu {
            Menu(String(localized: "New Slide")) {
                ForEach(Array(file.layouts.enumerated()), id: \.offset) { _, layout in
                    Button(layout.name.isEmpty ? String(localized: "Layout") : layout.name) {
                        act(editor, String(localized: "New Slide")) { file, slide in
                            let new = try file.addSlide(after: .some(slide), layout: layout.part)
                            return file.firstParagraph(on: new).map { RichSelection(at: RichPoint(paragraph: $0, offset: 0)) }
                        }
                    }
                }
            }
            Button(String(localized: "Duplicate Slide")) { act(editor, String(localized: "Duplicate Slide")) { _ = try $0.duplicateSlide($1); return nil } }
            Divider()
            Button(String(localized: "Move Up")) { move(-1) }.disabled(index == 0)
            Button(String(localized: "Move Down")) { move(1) }.disabled(index + 1 >= slides.count)
            let isHidden = slides.indices.contains(index) && slides[index].isHidden
            Button(isHidden ? String(localized: "Show Slide") : String(localized: "Hide Slide")) { act(editor, String(localized: "Hide Slide")) { try $0.setHidden($1, !isHidden); return nil } }
            Divider()
            Button(String(localized: "Delete Slide"), role: .destructive) { act(editor, String(localized: "Delete Slide")) { try $0.deleteSlide($1); return nil } }.disabled(slides.count < 2)
        } label: {
            Text(String(localized: "Slide \(index + 1)")).font(.callout.monospacedDigit()).lineLimit(1).frame(minWidth: 52, minHeight: Self.target, alignment: .leading)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .fixedSize()
        .help(String(localized: "Slide"))
        .accessibilityIdentifier("slides-slide")
    }

    private func objectMenu(_ editor: SlideEditor, _ object: Int) -> some View {
        menu("square.on.square.dashed", String(localized: "Shape"), id: "slides-shape") {
            Button(String(localized: "Duplicate")) { editor.session.act { EditOutcome(String(localized: "Duplicate"), object: try $0.duplicateShape(object)) } }
            Button(String(localized: "Bring to Front")) { editor.session.act { try $0.arrange(object, toFront: true); return EditOutcome(String(localized: "Bring to Front"), object: object) } }
            Button(String(localized: "Send to Back")) { editor.session.act { try $0.arrange(object, toFront: false); return EditOutcome(String(localized: "Send to Back"), object: object) } }
            Divider()
            Button(String(localized: "Delete"), role: .destructive) { editor.session.act { try $0.deleteShape(object); return EditOutcome(String(localized: "Delete")) } }
        }
    }

    private var tableMenu: some View {
        menu("tablecells", String(localized: "Table"), id: "word-table") { TableMenu(session: session) }
    }

    // MARK: - 动作

    private func setList(_ kind: RichList) {
        let next = format.list == kind ? nil : kind
        session.edit(String(localized: "List")) { try $0.setList(next, in: $1); return $1 }
    }
    private func indent(_ steps: Int) { session.edit(String(localized: "Indent")) { try $0.indent($1, by: steps); return $1 } }
    private func align(_ alignment: String) { session.edit(String(localized: "Alignment")) { try $0.align($1, alignment); return $1 } }

    private func setLink() {
        let text = linkText.trimmingCharacters(in: .whitespaces)
        // 平常人写网址不带 https://。
        let link = text.isEmpty ? nil : text.contains("://") || text.lowercased().hasPrefix("mailto:") ? text : text.contains("@") ? "mailto:" + text : "https://" + text
        session.edit(String(localized: "Link")) { try $0.setLink(link, in: $1); return $1 }
    }
}

/// 表格的行列操作：工具栏和 Mac 的右键菜单都用这一份清单。
struct TableMenu<File: OfficeFile>: View {
    let session: EditSession<File>

    static var items: [(title: String, change: RichTableChange)?] {
        [(String(localized: "Add Row Above"), .addRow(above: true)), (String(localized: "Add Row Below"), .addRow(above: false)),
         (String(localized: "Add Column Before"), .addColumn(before: true)), (String(localized: "Add Column After"), .addColumn(before: false)), nil,
         (String(localized: "Delete Row"), .deleteRow), (String(localized: "Delete Column"), .deleteColumn), (String(localized: "Delete Table"), .deleteTable)]
    }

    static func apply(_ change: RichTableChange, title: String, to session: EditSession<File>) {
        session.edit(title) { try $0.changeTable(at: $1.start.paragraph, change).map(RichSelection.init(at:)) }
    }

    var body: some View {
        let items = Self.items
        ForEach(items.indices, id: \.self) { index in
            if let item = items[index] { Button(item.title) { Self.apply(item.change, title: item.title, to: session) } } else { Divider() }
        }
    }
}
