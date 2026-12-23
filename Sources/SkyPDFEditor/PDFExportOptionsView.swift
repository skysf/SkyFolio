import SkyFolioTheme
import SkyPDF
import SwiftUI

/// 选全部页面还是指定页码，并列出保不住的东西。可以直接放进 `.sheet`，取消和导出按钮都在里面。
public struct PDFExportOptionsView: View {
    let pageCount: Int
    let cancel: () -> Void
    let export: ([Int]?) -> Void
    /// 选了哪些页会丢什么。nil 表示宿主已经查好，不随页码变。
    private let findLosses: (@Sendable ([Int]?) throws -> [PDFExportLoss])?
    /// 给的是哪一份内容。原文件变了、宿主换了一份，就重新查。
    private var request: UUID?
    private var afterChange = false
    @State private var losses: [PDFExportLoss]
    /// 正在查。查完之前不让导出，不然用户还没看到提示就过去了。
    @State private var checking: Bool
    /// 没查出来的原因。不知道会丢什么，就不能当成什么都不会丢：说明原因，不让导出，可以再查一次。
    @State private var problem: String?
    @State private var attempt = 0
    @State private var allPages = true
    @State private var ranges = ""
    @FocusState private var typing: Bool

    public init(pageCount: Int, losses: [PDFExportLoss], cancel: @escaping () -> Void, export: @escaping ([Int]?) -> Void) {
        self.pageCount = pageCount
        self.cancel = cancel
        self.export = export
        findLosses = nil
        _losses = State(initialValue: losses)
        _checking = State(initialValue: false)
    }

    /// 保不住什么由这里自己查，换了页码会重查。要把 PDF 解析一遍，在后台做，大文件不卡界面。
    public init(source: Data, markups: [PDFMarkup], pageCount: Int, cancel: @escaping () -> Void, export: @escaping ([Int]?) -> Void) {
        self.init(pageCount: pageCount, findLosses: { try PDFExporter.losses(exporting: source, markups: markups, pages: $0) }, cancel: cancel, export: export)
    }

    init(pageCount: Int, findLosses: @escaping @Sendable ([Int]?) throws -> [PDFExportLoss], cancel: @escaping () -> Void, export: @escaping ([Int]?) -> Void) {
        self.pageCount = pageCount
        self.cancel = cancel
        self.export = export
        self.findLosses = findLosses
        _losses = State(initialValue: [])
        _checking = State(initialValue: true)
    }

    /// 提示、选页和真的导出用同一份内容。原文件中途变了，宿主换一份 `afterChange` 的进来，这里说明原因并重新查。
    /// 用 `.sheet(isPresented:)` 放，换的时候面板不会关了又开。
    public init(_ request: PDFExportRequest, cancel: @escaping () -> Void, export: @escaping ([Int]?) -> Void) {
        self.init(source: request.source, markups: request.markups, pageCount: request.pageCount, cancel: cancel, export: export)
        self.request = request.id
        afterChange = request.afterChange
    }

    /// 要导出哪些页。页码填错时没有答案。
    private enum Choice: Equatable { case all, pages([Int]), invalid }
    private var choice: Choice { allPages ? .all : pages.map(Choice.pages) ?? .invalid }

    private struct Question: Equatable { let choice: Choice, request: UUID?, attempt: Int }

    private func check() async {
        guard let findLosses else { return }
        let wanted: [Int]?
        switch choice {
        case .invalid:
            losses = []
            problem = nil
            return
        case .all: wanted = nil
        case .pages(let pages): wanted = pages
        }
        checking = true
        // 正在打页码：停一下再查，不为每个数字解析一遍。
        if wanted != nil { try? await Task.sleep(for: .milliseconds(150)) }
        guard !Task.isCancelled else { return }
        let job = Task.detached(priority: .userInitiated) { Result { try findLosses(wanted) } }
        // 换了页码就不用把旧的查完。
        let found = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
        guard !Task.isCancelled else { return }
        switch found {
        case .success(let known): (losses, problem) = (known, nil)
        case .failure(let error): (losses, problem) = ([], error.localizedDescription)
        }
        checking = false
    }

    private var pages: [Int]? { PDFPageRanges.parse(ranges, pageCount: pageCount) }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // 提示可能有好几条，手机上键盘还要占掉一半：上面的能滚，按钮一直看得见。
            // 不用 ViewThatFits 在滚与不滚之间切换：键盘一弹出来就会换一个输入框，刚拿到的焦点又没了。
            #if os(iOS)
            ScrollView { choices.frame(maxWidth: .infinity, alignment: .leading) }.scrollBounceBehavior(.basedOnSize)
            #else
            choices
            #endif
            buttons
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 380)
        #else
        .frame(maxWidth: 480, maxHeight: .infinity, alignment: .top)
        .frame(maxWidth: .infinity)
        .presentationDetents([.medium, .large])
        #endif
        .background(FolioTheme.paper.color)
        .task(id: Question(choice: choice, request: request, attempt: attempt)) { await check() }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(String(localized: "Export PDF")).font(.headline).foregroundStyle(FolioTheme.ink.color)
            if afterChange {
                Label(String(localized: "This PDF just changed. Check your additions and pages, then export again."), systemImage: "arrow.triangle.2.circlepath")
                    .font(.callout)
                    .foregroundStyle(FolioTheme.accent.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("pdf-export-changed")
            }
            VStack(alignment: .leading, spacing: 10) {
                option(String(localized: "All pages (\(pageCount))"), selected: allPages) {
                    allPages = true
                    typing = false
                }
                .accessibilityIdentifier("pdf-export-all")
                HStack(spacing: 8) {
                    option(String(localized: "Pages"), selected: !allPages) {
                        allPages = false
                        typing = true
                    }
                    .accessibilityIdentifier("pdf-export-some")
                    TextField(String(localized: "1-3, 5, 8"), text: $ranges)
                        .textFieldStyle(.roundedBorder)
                        .focused($typing)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .keyboardType(.numbersAndPunctuation)
                        .submitLabel(.done)
                        #endif
                        .accessibilityLabel(String(localized: "Pages to export"))
                        .accessibilityIdentifier("pdf-export-pages")
                        // 直接点进输入框打字，就是要指定页码，不用先去点前面的圆圈。
                        .onChange(of: typing) { if typing { allPages = false } }
                        .onChange(of: ranges) { allPages = false }
                }
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(isWrong ? FolioTheme.accent.color : FolioTheme.secondaryInk.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("pdf-export-hint")
            }
            if let problem {
                VStack(alignment: .leading, spacing: 8) {
                    Label(String(localized: "SkyFolio couldn’t check what this export would lose. \(problem)"), systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(FolioTheme.accent.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("pdf-export-error")
                    Button(String(localized: "Try Again")) { attempt += 1 }
                        .disabled(checking)
                        .accessibilityIdentifier("pdf-export-retry")
                }
            }
            ForEach(losses, id: \.self) { loss in
                Label(Self.explanation(loss), systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(FolioTheme.ink.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("pdf-export-loss-\(loss.rawValue)")
            }
        }
    }

    private var buttons: some View {
        HStack {
            Spacer()
            Button(String(localized: "Cancel"), role: .cancel, action: cancel)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("pdf-export-cancel")
            Button(String(localized: "Export…")) { export(allPages ? nil : pages) }
                .keyboardShortcut(.defaultAction)
                .modifier(PDFProminentButton())
                .disabled(choice == .invalid || checking || problem != nil)
                .accessibilityIdentifier("pdf-export-confirm")
        }
        #if os(iOS)
        .controlSize(.large)
        #endif
    }

    private var isWrong: Bool { !allPages && !ranges.isEmpty && pages == nil }

    private var hint: String {
        if allPages { return String(localized: "The original PDF stays unchanged.") }
        if let pages { return pages.count == 1 ? String(localized: "1 page will be exported.") : String(localized: "\(pages.count) pages will be exported.") }
        if ranges.isEmpty { return String(localized: "Enter page numbers, such as 1-3, 5, 8.") }
        return String(localized: "Check the page numbers. Use a format like 1-3, 5, 8, up to page \(pageCount).")
    }

    static func explanation(_ loss: PDFExportLoss) -> String {
        switch loss {
        case .signature:
            String(localized: "This PDF is digitally signed. The signature won’t be valid in the exported file. The original keeps its signature.")
        case .attachments:
            String(localized: "Files attached to this PDF aren’t copied to the exported file. They stay in the original.")
        case .missingPages:
            String(localized: "Some additions are outside the pages of this PDF, so they can’t be exported.")
        case .annotations:
            String(localized: "Notes, stamps and shapes under your markup become part of the page and can’t be edited.")
        case .forms:
            String(localized: "Form fields may not be fillable in other apps.")
        case .text:
            String(localized: "Some text may not be searchable or copy correctly in the exported file. It looks the same.")
        case .leftOutContent:
            String(localized: "Parts of pages you left out may still be in the exported file.")
        case .features:
            String(localized: "Page labels, layers, special links and restrictions on printing or copying aren’t kept in the exported file.")
        }
    }

    private func option(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? FolioTheme.accent.color : FolioTheme.secondaryInk.color)
                Text(title).foregroundStyle(FolioTheme.ink.color)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        #if os(iOS)
        .frame(minHeight: 44)
        #endif
    }
}
