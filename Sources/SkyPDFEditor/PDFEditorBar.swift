import SkyFolioTheme
import SkyPDF
import SwiftUI

/// 工具栏。宽的一行放全，放不下就按次要程度一样样收起来，永远不把外面撑宽；
/// 窄的（iPhone、分屏）选中一项标注时换成那一项的按钮。触屏上每个按钮至少 44 点见方。
struct PDFEditorBar: View {
    let session: PDFEditSession
    let canvas: PDFCanvasModel
    let isNarrow: Bool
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
        Group {
            if isNarrow {
                ViewThatFits(in: .horizontal) {
                    narrow(steppers: true)
                    narrow(steppers: false)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    wide(titles: true, zoom: true, steppers: true)
                    wide(titles: false, zoom: true, steppers: true)
                    wide(titles: false, zoom: false, steppers: true)
                    wide(titles: false, zoom: false, steppers: false)
                    narrow(steppers: false)
                }
            }
        }
        .padding(.horizontal, 6)
        // 最小宽度 0：里面就算放不下也只挤自己，不会把画布一起撑到屏幕外面。
        .frame(minWidth: 0, maxWidth: .infinity)
        .frame(height: Self.target + 8)
        // 和系统工具栏一样不跟着超大字号放大，不然几个字就占满一行。
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .foregroundStyle(FolioTheme.ink.color)
        .background(FolioTheme.header.color)
    }

    // MARK: - 宽

    private func wide(titles: Bool, zoom: Bool, steppers: Bool) -> some View {
        HStack(spacing: 5) {
            pagesButton
            addText(titled: titles)
            addImage(titled: titles)
            if session.selectedMarkup != nil {
                divider
                selectionControls(steppers: steppers)
            }
            Spacer(minLength: 6)
            undoButtons
            divider
            if zoom { zoomControls }
            Text(String(localized: "\(canvas.page + 1) of \(session.pageSizes.count)"))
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
        .padding(.horizontal, 4)
    }

    // MARK: - 窄

    private func narrow(steppers: Bool) -> some View {
        HStack(spacing: 0) {
            if session.selectedMarkup != nil {
                // 正在输入时不放改字和删除（那时用不了），位置让给字号的加减。
                selectionControls(steppers: steppers || session.isEditingText)
                Spacer(minLength: 0)
                // 选中以后撤销还要够得着；别的按钮取消选中就回来。
                undoButtons
                if !session.isEditingText {
                    icon("checkmark", String(localized: "Done"), id: "pdf-deselect") { session.selection = nil }
                }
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
    }

    // MARK: - 零件

    private var pagesButton: some View {
        icon("sidebar.squares.left", String(localized: "Page Thumbnails"), id: "pdf-pages", action: togglePages)
    }

    private func addText(titled: Bool) -> some View {
        labeled("character.textbox", String(localized: "Text"), help: String(localized: "Add Text"), titled: titled, id: "pdf-add-text") {
            session.activate(canvas)
            session.addText()
        }
    }

    private func addImage(titled: Bool) -> some View {
        labeled("photo.badge.plus", String(localized: "Image"), help: String(localized: "Add Image"), titled: titled, id: "pdf-add-image", action: chooseImage)
    }

    @ViewBuilder private var undoButtons: some View {
        icon("arrow.uturn.backward", String(localized: "Undo"), id: "pdf-undo") { session.activate(canvas); session.undo() }
            .disabled(!session.canUndo && !session.isEditingText)
            // iPad 接键盘时用。打字时让给输入框自己。Mac 走菜单。
            #if os(iOS)
            .keyboardShortcut(session.isEditingText ? nil : KeyboardShortcut("z", modifiers: .command))
            #endif
        icon("arrow.uturn.forward", String(localized: "Redo"), id: "pdf-redo") { session.activate(canvas); session.redo() }
            .disabled(!session.canRedo || session.isEditingText)
            #if os(iOS)
            .keyboardShortcut(session.isEditingText ? nil : KeyboardShortcut("z", modifiers: [.command, .shift]))
            #endif
    }

    @ViewBuilder private func selectionControls(steppers: Bool) -> some View {
        if let text = selectedText {
            if steppers {
                icon("minus", String(localized: "Smaller Text"), id: "pdf-font-smaller") { session.setFontSize(text.fontSize - 2) }
                    .disabled(text.fontSize <= PDFMarkupText.fontSizes.lowerBound)
            }
            fontSize(text)
            if steppers {
                icon("plus", String(localized: "Larger Text"), id: "pdf-font-larger") { session.setFontSize(text.fontSize + 2) }
                    .disabled(text.fontSize >= PDFMarkupText.fontSizes.upperBound)
            }
            ColorPicker(String(localized: "Text Color"), selection: color(text), supportsOpacity: false)
                .labelsHidden()
                .frame(minWidth: Self.target, minHeight: Self.target)
                .fixedSize()
                .help(String(localized: "Text Color"))
                .accessibilityIdentifier("pdf-text-color")
            if !(isNarrow && session.isEditingText) {
                icon("pencil", String(localized: "Edit Text"), id: "pdf-edit-text") { session.activate(canvas); session.beginEditing() }
                    .disabled(session.isEditingText)
            }
        }
        if !(isNarrow && session.isEditingText) {
            icon("trash", String(localized: "Delete"), id: "pdf-delete") { session.activate(canvas); session.deleteSelection() }
                .disabled(session.isEditingText)
                // Mac 不挂快捷键：分屏时另一边正在打字，按删除键也会触发它。Mac 由文档视图的键盘事件处理。
                #if os(iOS)
                .keyboardShortcut(session.isEditingText ? nil : KeyboardShortcut(.delete, modifiers: []))
                #endif
        }
    }

    private func fontSize(_ text: PDFMarkupText) -> some View {
        Menu {
            ForEach([8, 10, 12, 14, 18, 24, 36, 48, 72], id: \.self) { size in
                Button("\(size)") { session.setFontSize(CGFloat(size)) }
            }
        } label: {
            Text("\(Int(text.fontSize.rounded()))").font(.callout.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.6)
                .frame(width: Self.target, height: Self.target)
                .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
        .help(String(localized: "Font Size"))
        .accessibilityLabel(String(localized: "Font Size"))
        .accessibilityValue("\(Int(text.fontSize.rounded()))")
        .accessibilityIdentifier("pdf-font-size")
    }

    @ViewBuilder private var zoomControls: some View {
        icon("minus.magnifyingglass", String(localized: "Zoom Out"), id: "pdf-zoom-out") { canvas.zoomOut() }
        Button { canvas.zoomToFit() } label: {
            Text("\(Int((canvas.zoom * 100).rounded()))%").font(.callout.monospacedDigit()).lineLimit(1)
                .frame(minWidth: 42, minHeight: Self.target)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(String(localized: "Zoom to Fit"))
        .accessibilityIdentifier("pdf-zoom-fit")
        icon("plus.magnifyingglass", String(localized: "Zoom In"), id: "pdf-zoom-in") { canvas.zoomIn() }
    }

    private var divider: some View {
        FolioTheme.rule.color.frame(width: 0.5, height: Self.target * 0.65).padding(.horizontal, 2)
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
