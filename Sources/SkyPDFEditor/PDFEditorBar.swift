import SkyFolioTheme
import SkyPDF
import SwiftUI

/// 工具栏。宽的一行放全；窄的（iPhone、Mac 的窄分屏）选中一项标注时换成那一项的按钮，每个按钮都留够大小。
struct PDFEditorBar: View {
    let session: PDFEditSession
    let isNarrow: Bool
    let width: CGFloat
    let togglePages: () -> Void
    let chooseImage: () -> Void
    let export: () -> Void
    @Environment(\.self) private var environment

    #if os(iOS)
    private static let target: CGFloat = 44
    private static let icon = Font.system(size: 19)
    #else
    private static let target: CGFloat = 28
    private static let icon = Font.system(size: 14)
    #endif

    private var selectedText: PDFMarkupText? {
        if case .text(let text) = session.selectedMarkup?.content { text } else { nil }
    }

    var body: some View {
        HStack(spacing: isNarrow ? 0 : 6) {
            if isNarrow { narrow } else { wide }
        }
        .padding(.horizontal, isNarrow ? 6 : 10)
        .frame(height: Self.target + 8)
        .frame(maxWidth: .infinity)
        .foregroundStyle(FolioTheme.ink.color)
        .background(FolioTheme.header.color)
    }

    // MARK: - 宽

    @ViewBuilder private var wide: some View {
        pagesButton
        addText(titled: width > 760)
        addImage(titled: width > 760)
        if session.selectedMarkup != nil {
            divider
            selectionControls
        }
        Spacer(minLength: 8)
        undoButtons
        divider
        zoomControls
        Text(String(localized: "\(session.page + 1) of \(session.pageSizes.count)"))
            .font(.callout.monospacedDigit())
            .foregroundStyle(FolioTheme.secondaryInk.color)
            .lineLimit(1)
            .fixedSize()
            .accessibilityIdentifier("pdf-page-number")
        Button(action: export) {
            Label(String(localized: "Export…"), systemImage: "square.and.arrow.up").font(.callout.weight(.semibold)).lineLimit(1)
        }
        .buttonStyle(.borderedProminent)
        .tint(FolioTheme.accent.color)
        .fixedSize()
        .help(String(localized: "Export a new PDF with your additions (⌘E)"))
        .accessibilityIdentifier("pdf-export")
    }

    // MARK: - 窄

    @ViewBuilder private var narrow: some View {
        if session.selectedMarkup != nil {
            selectionControls
            Spacer(minLength: 0)
            // 选中以后撤销还要够得着；别的按钮取消选中就回来。
            undoButtons
            icon("checkmark", String(localized: "Done"), id: "pdf-deselect") { session.selection = nil }
        } else {
            pagesButton
            Spacer(minLength: 0)
            addText(titled: false)
            Spacer(minLength: 0)
            addImage(titled: false)
            Spacer(minLength: 0)
            undoButtons
            Spacer(minLength: 0)
            icon("square.and.arrow.up", String(localized: "Export…"), id: "pdf-export", action: export)
        }
    }

    // MARK: - 零件

    private var pagesButton: some View {
        icon("sidebar.squares.left", String(localized: "Page Thumbnails"), id: "pdf-pages", action: togglePages)
    }

    private func addText(titled: Bool) -> some View {
        labeled("character.textbox", String(localized: "Text"), help: String(localized: "Add Text"), titled: titled, id: "pdf-add-text") {
            session.addText()
        }
    }

    private func addImage(titled: Bool) -> some View {
        labeled("photo.badge.plus", String(localized: "Image"), help: String(localized: "Add Image"), titled: titled, id: "pdf-add-image", action: chooseImage)
    }

    @ViewBuilder private var undoButtons: some View {
        icon("arrow.uturn.backward", String(localized: "Undo"), id: "pdf-undo") { session.undo() }
            .disabled(!session.canUndo && !session.isEditingText)
        icon("arrow.uturn.forward", String(localized: "Redo"), id: "pdf-redo") { session.redo() }
            .disabled(!session.canRedo || session.isEditingText)
    }

    @ViewBuilder private var selectionControls: some View {
        if let text = selectedText {
            icon("minus", String(localized: "Smaller Text"), id: "pdf-font-smaller") { session.setFontSize(text.fontSize - 2) }
                .disabled(text.fontSize <= PDFMarkupText.fontSizes.lowerBound)
            Menu {
                ForEach([10, 12, 14, 18, 24, 36, 48, 72], id: \.self) { size in
                    Button("\(size)") { session.setFontSize(CGFloat(size)) }
                }
            } label: {
                Text("\(Int(text.fontSize.rounded()))").font(.callout.monospacedDigit())
            }
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .frame(minWidth: 26, minHeight: Self.target)
            .fixedSize()
            .help(String(localized: "Font Size"))
            .accessibilityLabel(String(localized: "Font Size"))
            .accessibilityValue("\(Int(text.fontSize.rounded()))")
            .accessibilityIdentifier("pdf-font-size")
            icon("plus", String(localized: "Larger Text"), id: "pdf-font-larger") { session.setFontSize(text.fontSize + 2) }
                .disabled(text.fontSize >= PDFMarkupText.fontSizes.upperBound)
            ColorPicker(String(localized: "Text Color"), selection: color(text), supportsOpacity: false)
                .labelsHidden()
                .frame(minWidth: Self.target, minHeight: Self.target)
                .fixedSize()
                .help(String(localized: "Text Color"))
                .accessibilityIdentifier("pdf-text-color")
            icon("pencil", String(localized: "Edit Text"), id: "pdf-edit-text") { session.beginEditing() }
                .disabled(session.isEditingText)
        }
        icon("trash", String(localized: "Delete"), id: "pdf-delete") { session.deleteSelection() }
            .disabled(session.isEditingText)
            // Mac 不挂快捷键：分屏时另一边正在打字，按删除键也会触发它。Mac 由文档视图的键盘事件处理。
            #if os(iOS)
            .keyboardShortcut(session.isEditingText ? nil : KeyboardShortcut(.delete, modifiers: []))
            #endif
    }

    @ViewBuilder private var zoomControls: some View {
        icon("minus.magnifyingglass", String(localized: "Zoom Out"), id: "pdf-zoom-out") { session.canvas.zoomOut() }
        Button { session.canvas.zoomToFit() } label: {
            Text("\(Int((session.canvas.zoom * 100).rounded()))%").font(.callout.monospacedDigit()).frame(minWidth: 40, minHeight: Self.target)
        }
        .buttonStyle(.plain)
        .help(String(localized: "Zoom to Fit"))
        .accessibilityIdentifier("pdf-zoom-fit")
        icon("plus.magnifyingglass", String(localized: "Zoom In"), id: "pdf-zoom-in") { session.canvas.zoomIn() }
    }

    private var divider: some View {
        FolioTheme.rule.color.frame(width: 0.5, height: Self.target * 0.65).padding(.horizontal, 3)
    }

    private func icon(_ name: String, _ title: String, id: String, action: @escaping () -> Void) -> some View {
        labeled(name, title, help: title, titled: false, id: id, action: action)
    }

    private func labeled(_ name: String, _ title: String, help: String, titled: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: name).font(Self.icon)
                if titled { Text(title).font(.callout).lineLimit(1) }
            }
            .frame(minWidth: Self.target, minHeight: Self.target)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(help)
        .accessibilityLabel(help)
        .accessibilityIdentifier(id)
    }

    private func color(_ text: PDFMarkupText) -> Binding<Color> {
        Binding {
            Color(.sRGB, red: text.color.red, green: text.color.green, blue: text.color.blue, opacity: text.color.alpha)
        } set: { color in
            let picked = color.resolve(in: environment)
            func unit(_ value: Float) -> Double { min(1, max(0, (Double(value) * 1000).rounded() / 1000)) }
            session.setColor(PDFMarkupColor(red: unit(picked.red), green: unit(picked.green), blue: unit(picked.blue)))
        }
    }
}
