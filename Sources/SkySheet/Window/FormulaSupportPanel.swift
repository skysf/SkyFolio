import AppKit
import SkySheetCore
import SwiftUI

extension AppDelegate {
    @objc func showFormulaSupport(_ sender: Any?) {
        let workspace = WorkspaceWindowController.shared
        guard let parent = NSApp.keyWindow ?? workspace.window, parent.attachedSheet == nil,
              parent.sheetParent == nil else { return }
        if !parent.isVisible { parent.makeKeyAndOrderFront(nil) }
        // 分屏取打开面板时有焦点的工作簿。停在主页或只读文档时，函数目录仍然能单独查。
        let document = parent === workspace.window ? workspace.activeDocument : parent.windowController?.document as? NSDocument
        let model = FormulaSupportModel(document: document as? WorkbookDocument)
        let panel = NSPanel()
        panel.title = String(localized: "Formula Support")
        panel.styleMask = [.titled]
        let controller = NSHostingController(rootView: FormulaSupportPanel(model: model) { [weak panel] response in
            guard let panel else { return }
            panel.sheetParent?.endSheet(panel, returnCode: response)
        })
        panel.contentViewController = controller
        panel.setContentSize(controller.view.fittingSize)
        parent.beginSheet(panel) { [weak panel] response in
            model.cancelScan()
            panel?.orderOut(nil)
            if response == .OK { model.revealWorkbook() }
        }
    }
}

private struct FormulaSupportPanel: View {
    let model: FormulaSupportModel
    let close: (NSApplication.ModalResponse) -> Void
    @State private var showIssues = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(localized: "Formula Support")).font(.title2.bold())
            if model.session != nil {
                Picker(String(localized: "Show"), selection: $showIssues) {
                    Text(String(localized: "Supported Functions")).tag(false)
                    Text(String(localized: "Workbook Issues")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            if showIssues, model.session != nil {
                WorkbookFormulaIssues(model: model) { close(.OK) }
            } else {
                SupportedFunctionsView()
            }
            HStack {
                Spacer()
                Button(String(localized: "Done")) { close(.cancel) }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 540, height: 460)
    }
}

struct SupportedFunctionsView: View {
    @State private var category: String?
    @State private var search = ""

    static func names(category: String?, search: String) -> [String] {
        let names = category.flatMap { category in FunctionLibrary.groups.first { $0.category == category }?.names }
            ?? FunctionLibrary.names
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? names : names.filter { $0.localizedCaseInsensitiveContains(term) }
    }

    var body: some View {
        HStack {
            TextField(String(localized: "Search functions"), text: $search)
            Picker(String(localized: "Category"), selection: $category) {
                Text(String(localized: "All Categories")).tag(nil as String?)
                ForEach(FunctionLibrary.groups, id: \.category) { group in
                    Text(String(localized: group.title)).tag(Optional(group.category))
                }
            }
            .labelsHidden()
            .fixedSize()
        }
        let names = Self.names(category: category, search: search)
        List(names, id: \.self) { name in
            Text(verbatim: name).monospaced()
        }
        .overlay {
            if names.isEmpty { Text(String(localized: "No matching functions")).foregroundStyle(.secondary) }
        }
    }
}

private struct WorkbookFormulaIssues: View {
    let model: FormulaSupportModel
    let didJump: () -> Void
    @State private var jumpFailed = false

    var body: some View {
        let hasDraft = model.session?.editing != nil
        let visibility = Dictionary(model.session?.workbook.sheets.map { ($0.id, $0.visibility) } ?? [],
                                    uniquingKeysWith: { first, _ in first })
        HStack {
            if hasDraft {
                Text(String(localized: "Finish editing the current cell to jump to a formula."))
            } else if model.needsRefresh || jumpFailed {
                Text(String(localized: "The workbook has changed. Refresh to check again."))
            }
            Spacer()
            Button(String(localized: "Refresh")) {
                jumpFailed = false
                Task { await model.refresh() }
            }
        }
        let report = model.report
        List(report?.issues ?? [], id: \.rowID) { issue in
            let currentVisibility = visibility[issue.sheetID]
            Button {
                if let report, model.selectIssue(issue, version: report.version) { didJump() }
                else { jumpFailed = true }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: "\(FormulaRewriter.quotedSheetName(issue.sheetName))!\(issue.address.a1)")
                            .font(.headline)
                        switch currentVisibility ?? issue.sheetVisibility {
                        case .visible: EmptyView()
                        case .hidden: Text(String(localized: "Hidden sheet")).foregroundStyle(.secondary)
                        case .veryHidden: Text(String(localized: "Very hidden sheet")).foregroundStyle(.secondary)
                        }
                    }
                    if issue.source.isEmpty {
                        Text(String(localized: "No formula text available")).italic()
                    } else {
                        Text(verbatim: "=" + issue.source).monospaced()
                    }
                    ForEach(issue.reasons.indices, id: \.self) { index in
                        Text(String(localized: issue.reasons[index].message)).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(hasDraft || currentVisibility != .visible)
        }
        .overlay {
            if model.isChecking {
                ProgressView(String(localized: "Checking formulas…"))
            } else if report?.issues.isEmpty == true {
                Text(String(localized: "No formula compatibility issues found.")).foregroundStyle(.secondary)
            }
        }
        .task {
            if model.report == nil, !model.isChecking { await model.refresh() }
        }
        .onDisappear { model.cancelScan() }
    }
}

private extension FormulaIssue {
    var rowID: String { "\(sheetID):\(address.a1)" }
}
