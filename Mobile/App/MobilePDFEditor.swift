import PhotosUI
import SkyDocs
import SkyFolioTheme
import SkyPDF
import SkyPDFEditor
import SwiftUI
import UniformTypeIdentifiers

/// PDF 的移动端宿主：页面和工具都在三端共用的 PDFEditorView，这里管选图片、导出、关闭和该让用户知道的事。
struct MobilePDFEditor: View {
    @Bindable var pdf: MobilePDF
    let close: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var choosingImage = false
    @State private var choosingPhoto = false
    @State private var choosingFile = false
    @State private var photo: PhotosPickerItem?
    @State private var choosingPages = false
    @State private var request: ExportRequest?
    @State private var saving: ExportFile?
    @State private var exportedName: String?
    @State private var working: String?
    @State private var showClose = false

    private struct ExportRequest { let pages: [Int]? }

    var body: some View {
        VStack(spacing: 0) {
            notices
            PDFEditorView(session: pdf.session, chooseImage: { choosingImage = true }, export: chooseExport)
                // 原文件变了会换一个会话，画布里按旧页面记的状态不能留。
                .id(ObjectIdentifier(pdf.session))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // 不用 confirmationDialog：iOS 26 起它是带箭头的浮层，箭头会指着页面中间的空白处。
                .alert(String(localized: "Add Image"), isPresented: $choosingImage) {
                    Button(String(localized: "Photo Library")) { choosingPhoto = true }
                    Button(String(localized: "Files")) { chooseFile() }
                    Button(String(localized: "Cancel"), role: .cancel) {}
                }
                // 系统的选择器在另一个进程里，只把选中的那张交过来，不需要相册权限。
                .photosPicker(isPresented: $choosingPhoto, selection: $photo, matching: .images, preferredItemEncoding: .current)
                .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.image], onCompletion: addFile)
        }
        .disabled(working != nil)
        .overlay {
            if let working {
                ProgressView(working)
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .background(FolioTheme.paper.color)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(String(localized: "Close")) { requestClose() }.accessibilityIdentifier("close-document")
            }
            ToolbarItem(placement: .principal) { title }
        }
        .onChange(of: photo) { _, item in if let item { addPhoto(item) } }
        // 等选项页收起来再导出：它还没收完时弹保存面板，系统会直接丢掉。
        .sheet(isPresented: $choosingPages, onDismiss: startExport) {
            PDFExportOptionsView(source: pdf.source, markups: pdf.session.markups, pageCount: pdf.session.pageSizes.count,
                                 cancel: { choosingPages = false }, export: { pages in
                request = ExportRequest(pages: pages)
                choosingPages = false
            })
        }
        .fileExporter(isPresented: Binding(get: { saving != nil }, set: { if !$0 { saving = nil } }), document: saving,
                      contentTypes: [.pdf], defaultFilename: pdf.exportName, onCompletion: exportSaved,
                      onCancellation: { Task { await pdf.saveFinished() } })
        .alert(String(localized: "PDF"), isPresented: Binding(get: { pdf.problem != nil }, set: { if !$0 { pdf.problem = nil } })) {
            Button(String(localized: "OK")) {}
        } message: { Text(pdf.problem ?? "") }
        .confirmationDialog(String(localized: "Your latest markups aren’t saved"), isPresented: $showClose, titleVisibility: .visible) {
            Button(String(localized: "Close Without Saving"), role: .destructive) { close() }
            Button(String(localized: "Cancel"), role: .cancel) {}
        }
        .onAppear { Task { await pdf.resumeMonitoring() } }
        .onDisappear { pdf.saveInBackground() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                pdf.pauseMonitoring()
                pdf.saveInBackground()
            }
            if phase == .active { Task { await pdf.resumeMonitoring() } }
        }
    }

    private var title: some View {
        VStack(spacing: 0) {
            Text(pdf.access.url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
            if let status {
                Text(status).font(.caption2).foregroundStyle(FolioTheme.secondaryInk.color)
                    .accessibilityIdentifier("pdf-draft-status")
            }
        }
    }

    /// 标注不写进原文件，也不跨设备。写明存在本机，免得用户以为原 PDF 已经改了。
    private var status: String? {
        if pdf.hasUnsavedMarkups { return pdf.saving ? String(localized: "Saving…") : String(localized: "Not saved") }
        return pdf.session.markups.isEmpty ? nil : String(localized: "Markups saved on this device")
    }

    @ViewBuilder private var notices: some View {
        if let draftProblem = pdf.draftProblem {
            notice(String(localized: "Your markups couldn’t be saved on this device. \(draftProblem)"), id: "pdf-draft-problem") {
                Button(String(localized: "Retry")) { Task { _ = await pdf.finish() } }
            }
        }
        if pdf.sourceChanged {
            notice(String(localized: "The original PDF changed after you added these markups. Check their positions."), id: "pdf-source-changed") {
                Button(String(localized: "OK")) { pdf.acceptChangedSource() }.accessibilityIdentifier("pdf-accept-changed")
            }
        }
        if let exportedName, let file = pdf.exported {
            notice(String(localized: "Exported “\(exportedName)”"), id: "pdf-exported") {
                ShareLink(item: file.url) { Label(String(localized: "Share"), systemImage: "square.and.arrow.up") }
                Button(String(localized: "Dismiss"), systemImage: "xmark") { self.exportedName = nil }
                    .labelStyle(.iconOnly)
            }
        }
    }

    private func notice(_ text: String, id: String, @ViewBuilder actions: () -> some View) -> some View {
        HStack(spacing: 12) {
            Text(text).font(.footnote).foregroundStyle(FolioTheme.ink.color).accessibilityIdentifier(id)
            Spacer(minLength: 0)
            actions().font(.footnote.weight(.semibold))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(FolioTheme.header.color)
    }

    private func requestClose() {
        Task { if await pdf.finish() { close() } else { showClose = true } }
    }

    // MARK: - 图片

    private func addPhoto(_ item: PhotosPickerItem) {
        photo = nil
        run(String(localized: "Adding Image…")) {
            guard let data = try await item.loadTransferable(type: Data.self) else { throw CocoaError(.fileReadUnknown) }
            try pdf.session.addImage(data)
        }
    }

    private func chooseFile() {
        #if DEBUG
        // 模拟器里「文件」选择器进不了 App 自己的文件夹（iOS 27.2，2026-12-24）。UI 测试直接给出 Documents 里的图片名，
        // 后面读文件、加图片走的是同一条路。
        if let name = ProcessInfo.processInfo.environment["SKYFOLIO_TEST_IMAGE"] {
            return addFile(.success(URL.documentsDirectory.appendingPathComponent(name)))
        }
        #endif
        choosingFile = true
    }

    private func addFile(_ result: Result<URL, Error>) {
        // 权限要在选择器的回调里就拿到，不等后台任务开始。
        let access = result.map { DocumentFileAccess($0) }
        run(String(localized: "Adding Image…")) {
            let access = try access.get()
            let data = try await Task.detached(priority: .userInitiated) {
                try access.read { try DocumentBytes.read($0, limit: PDFSource.byteLimit) }
            }.value
            try pdf.session.addImage(data)
        }
    }

    // MARK: - 导出

    private func chooseExport() {
        exportedName = nil
        pdf.session.finishEditing()
        choosingPages = true
    }

    private func startExport() {
        guard let request else { return }
        self.request = nil
        run(String(localized: "Exporting…")) {
            try await pdf.export(pages: request.pages)
            saving = pdf.exported.map(ExportFile.init)
        }
    }

    private func exportSaved(_ result: Result<URL, Error>) {
        Task {
            let kept = await pdf.saveFinished()
            switch result {
            case .success(let url): if kept { exportedName = url.lastPathComponent }
            case .failure(let error) where (error as? CocoaError)?.code == .userCancelled: break
            case .failure(let error): pdf.problem = error.localizedDescription
            }
        }
    }

    private func run(_ title: String, _ work: @escaping @MainActor () async throws -> Void) {
        working = title
        Task {
            defer { working = nil }
            do { try await work() }
            catch where (error as? CocoaError)?.code == .userCancelled {}
            catch { pdf.problem = error.localizedDescription }
        }
    }
}

private struct ExportFile: FileDocument {
    static let readableContentTypes: [UTType] = [.pdf]
    let file: ExportedPDF

    init(_ file: ExportedPDF) { self.file = file }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.featureUnsupported) }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try FileWrapper(url: file.url, options: .immediate)
    }
}
