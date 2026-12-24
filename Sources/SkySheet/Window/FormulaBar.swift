import AppKit
import SkyFolioTheme
import SkySheetCore
import SwiftUI

/// 公式栏：活动格的地址，和它里面真正存的东西（公式原文，或者没格式化的值）。点进去可以改，
/// 和格内的编辑框是同一份文字（session.editing）。
/// 我们算不了的公式（设计 5.3 节「未重算」）在右边标出来，鼠标停上去看原因。
struct FormulaBar: View {
    let session: SheetSession
    let spreadsheet: SpreadsheetView

    var body: some View {
        let cursor = session.editing?.address ?? session.selection.cursor
        let cell = session.sheet.cells[cursor]
        HStack(spacing: 0) {
            Text(cursor.a1)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(FolioTheme.ink.color)
                .frame(width: 72, alignment: .leading)
                .padding(.leading, 10)
            Divider().frame(height: 16)
            Text("fx")
                .font(.system(size: 12, design: .serif).italic())
                .foregroundStyle(FolioTheme.accent.color)
                .padding(.horizontal, 8)
            FormulaField(session: session, spreadsheet: spreadsheet)
            Spacer(minLength: 8)
            if session.editing == nil, case .notRecalculated(let reason)? = cell?.formula?.status {
                Label("Not recalculated", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .help("SkyFolio shows the value saved in the file: \(reason).")
                    .padding(.trailing, 10)
            } else if session.editing == nil, let note = arrayNote(cell, at: cursor) {
                Label(note.title, systemImage: note.icon)
                    .font(.system(size: 11))
                    .foregroundStyle(note.isProblem ? Color.orange : FolioTheme.secondaryInk.color)
                    .help(note.detail)
                    .padding(.trailing, 10)
            }
        }
        .frame(height: 28)
        .background(FolioTheme.paper.color)
    }
}

private extension FormulaBar {
    struct ArrayNote {
        let title: String, icon: String, detail: String
        var isProblem = false
    }

    /// 数组公式铺出来的格子自己没有公式，说明它是哪一格算出来的；铺不开的说明为什么。
    func arrayNote(_ cell: Cell?, at address: CellAddress) -> ArrayNote? {
        guard let cell else { return nil }
        if cell.isSpilled, let anchor = session.sheet.spillAnchor(of: address) {
            return ArrayNote(title: String(localized: "Filled by \(anchor.a1)"), icon: "arrow.down.right", detail: session.rawText(at: anchor))
        }
        if cell.formula?.isDynamicArray == true, cell.value == .error(.other("#SPILL!")) {
            return ArrayNote(title: String(localized: "No room for the result"), icon: "exclamationmark.triangle", detail: String(localized: """
                This formula gives several values, and some of the cells it needs below or to the right are not empty, are merged, \
                or belong to an Excel table.
                """), isProblem: true)
        }
        return nil
    }
}

/// 公式栏里的文字框。用 AppKit 的 NSTextField：回车、Tab、Esc 要和格内编辑框一样处理。
private struct FormulaField: NSViewRepresentable {
    let session: SheetSession
    let spreadsheet: SpreadsheetView

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 12)
        field.textColor = FolioTheme.ink.native
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.cell?.allowsUndo = false
        field.lineBreakMode = .byTruncatingTail
        field.delegate = context.coordinator
        spreadsheet.formulaField = field
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        field.isEditable = !session.isEditingLocked
        let text = session.editing?.text ?? session.rawText(at: session.selection.cursor)
        // 公式栏自己在打字时不回写，免得冲掉光标位置和输入法的拼音。
        let typingHere = field.currentEditor() != nil && session.editing?.origin == .formulaBar
        if !typingHere, field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(session: session, spreadsheet: spreadsheet) }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        let session: SheetSession
        weak var spreadsheet: SpreadsheetView?

        init(session: SheetSession, spreadsheet: SpreadsheetView) {
            self.session = session
            self.spreadsheet = spreadsheet
        }

        /// 开始打字（不是点进来那一下）：格内正在编辑的接着编，没有就从活动格开始。
        func controlTextDidBeginEditing(_ notification: Notification) {
            guard !session.isEditingLocked else { return }
            if session.editing == nil {
                session.beginEditing(.formulaBar)
            } else {
                session.editing?.origin = .formulaBar
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard !session.isEditingLocked else { return }
            guard let field = notification.object as? NSTextField else { return }
            if session.editing == nil { session.beginEditing(.formulaBar) }
            session.editing?.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if session.editing?.picked != nil, spreadsheet?.handleReferenceArrow(selector) == true { return true }
            let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
            switch selector {
            case #selector(NSResponder.insertNewline(_:)): finish { $0.commitEditing(rows: shift ? -1 : 1) }
            case #selector(NSResponder.insertTab(_:)): finish { $0.commitEditing(columns: 1) }
            case #selector(NSResponder.insertBacktab(_:)): finish { $0.commitEditing(columns: -1) }
            case #selector(NSResponder.cancelOperation(_:)): finish { $0.cancelEditing() }
            default: return false
            }
            return true
        }

        private func finish(_ action: (SheetSession) -> Void) {
            action(session)
            session.focusGrid?()
        }
    }
}
