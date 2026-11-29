import SwiftUI
import UniformTypeIdentifiers
import SkyFolioTheme
import SkyDocs
import SkyMarkdown
import SkyDocumentPreview
import SkyWord
import QuickLook
import WebKit

@main
struct SkyFolioApp: App {
    var body: some Scene { WindowGroup { DocumentLibrary().tint(FolioTheme.accent.color) } }
}

struct DocumentLibrary: View {
    @Environment(\.scenePhase) private var phase
    @State private var book: MobileWorkbook?
    @State private var document: MobileDocument?
    @State private var localFiles: [URL] = []
    @State private var picker = false
    @State private var opening: UUID?
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Group {
                if let book {
                    WorkbookEditor(book: book, close: {
                        if book.finish() { self.book = nil; refresh() }
                    }, openDocument: { open($0, replacingEditor: true) })
                    .id(ObjectIdentifier(book))
                } else if let document {
                    documentPreview(document).id(ObjectIdentifier(document.access))
                } else {
                    List {
                        Button { picker = true } label: {
                            Label(String(localized: "Open File…"), systemImage: "folder")
                        }.accessibilityIdentifier("open-workbook")
                        if !localFiles.isEmpty {
                            Section(String(localized: "On This Device")) {
                                ForEach(localFiles, id: \.self) { url in
                                    Button { open(url) } label: {
                                        Label(url.lastPathComponent, systemImage: DocumentKind(url: url)?.isWorkbook == true ? "tablecells" : "doc.text")
                                    }.accessibilityIdentifier("file-\(url.lastPathComponent)")
                                }
                            }
                        }
                    }
                    .scrollContentBackground(.hidden).background(FolioTheme.paper.color)
                    .navigationTitle(String(localized: "SkyFolio"))
                }
            }
            .disabled(opening != nil)
            .overlay { if opening != nil { ProgressView(String(localized: "Opening…")).padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) } }
        }
        // 部分文件提供方只报 public.data，能否读由所选文件的扩展名和实际解析共同确定。
        .fileImporter(isPresented: $picker, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): open(url)
            case .failure(let error) where (error as? CocoaError)?.code == .userCancelled: break
            case .failure(let error): problem = error.localizedDescription
            }
        }
        .onAppear { refresh() }
        .onOpenURL { url in if url.isFileURL { open(url) } }
        .onChange(of: phase) { _, next in
            if next == .background { book?.finishInBackground() }
            if next == .active, book == nil, document == nil { refresh() }
        }
        .alert(String(localized: "Couldn't Open File"), isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button(String(localized: "OK")) {}
        } message: { Text(problem ?? "") }
    }

    private func documentPreview(_ document: MobileDocument) -> some View {
        Group {
            switch document.content {
            case .markdown(let content):
                MarkdownWebView(content: content, access: document.access, open: { open($0) })
                    .accessibilityIdentifier("markdown-preview")
            case .word:
                WordSystemPreview(access: document.access).accessibilityIdentifier("word-preview")
            }
        }
            .navigationTitle(document.access.url.lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Close")) { self.document = nil; refresh() }
                        .accessibilityIdentifier("close-document")
                }
            }
    }

    private func refresh() {
        localFiles = ((try? FileManager.default.contentsOfDirectory(at: .documentsDirectory, includingPropertiesForKeys: nil,
                                                                     options: [.skipsHiddenFiles])) ?? [])
            .filter { DocumentKind(url: $0) != nil }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private func open(_ url: URL, replacingEditor: Bool = false) {
        guard let kind = DocumentKind(url: url) else {
            problem = String(localized: "Choose an Excel, CSV, TSV, Markdown or Word Open XML file.")
            return
        }
        guard replacingEditor || book?.finish() != false else { return }
        let request = UUID()
        let access = DocumentFileAccess(url)
        opening = request
        Task {
            defer { if opening == request { opening = nil } }
            do {
                if kind.isWorkbook {
                    let loaded = try await MobileWorkbook.open(access)
                    if opening == request { book = loaded; document = nil }
                } else {
                    let loaded = try await MobileDocument.open(access, kind: kind)
                    if opening == request { document = loaded; book = nil }
                }
            } catch { if opening == request { problem = error.localizedDescription } }
        }
    }
}

private struct MobileDocument: Sendable {
    enum Content: Sendable {
        case markdown(MarkdownDocumentContent)
        case word
    }

    let access: DocumentFileAccess
    let content: Content

    static func open(_ access: DocumentFileAccess, kind: DocumentKind) async throws -> MobileDocument {
        try await Task.detached(priority: .userInitiated) {
            let content: Content
            if kind == .word {
                let bytes = try access.read { try DocumentBytes.read($0, limit: DocxReader.byteLimit) }
                _ = try DocxReader.read(bytes)
                content = .word
            } else {
                let bytes = try access.read { try DocumentBytes.read($0, limit: MarkdownReader.byteLimit) }
                content = .markdown(try MarkdownReader.read(bytes))
            }
            return MobileDocument(access: access, content: content)
        }.value
    }
}

private struct MarkdownWebView: UIViewRepresentable {
    let content: MarkdownDocumentContent
    let access: DocumentFileAccess
    let open: (URL) -> Void

    func makeCoordinator() -> MarkdownPreview { MarkdownPreview(openDocument: open) }

    func makeUIView(context: Context) -> WKWebView {
        let preview = context.coordinator
        preview.load(content, from: access.url)
        return preview.view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}
}

private struct WordSystemPreview: UIViewControllerRepresentable {
    let access: DocumentFileAccess

    func makeCoordinator() -> Coordinator { Coordinator(access: access) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
        // 系统视图在更新正文页时也需要访问授权路径。
        let access: DocumentFileAccess
        init(access: DocumentFileAccess) { self.access = access }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            access.url as NSURL
        }
        nonisolated func previewController(_ controller: QLPreviewController,
                                          editingModeFor previewItem: any QLPreviewItem) -> QLPreviewItemEditingMode {
            .disabled
        }
    }
}
