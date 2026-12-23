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
    /// 选页码、画、存，从头到尾用的同一份内容。
    @State private var request: PDFExportRequest?
    @State private var choosingPages = false
    @State private var chosen: Chosen?
    /// 导出的结果属于这个窗口。同一份 PDF 开着两个窗口时，不能分享成另一个窗口导出的。
    @State private var ready: ExportedPDF?
    /// 存之前原文件变了：等这一页收起来，再从选页码开始。
    @State private var startsOver = false
    @State private var saved: Saved?
    /// 上次存到的文件夹，这次还从那里开始。
    @State private var lastFolder: URL?
    @State private var working: String?
    @State private var showClose = false

    private struct Chosen {
        let request: PDFExportRequest
        let pages: [Int]?
    }

    private struct Saved {
        let file: ExportedPDF
        let name: String
        let folder: String
    }

    var body: some View {
        // 在这里读一次，选项页才跟着它更新。只在 sheet 的闭包里读，第一次弹出来拿到的可能还是 nil。
        let request = self.request
        VStack(spacing: 0) {
            notices
            PDFEditorView(session: pdf.session, chooseImage: { choosingImage = true }, export: { chooseExport() })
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
        // 等选项页收起来再导出：它还没收完时再弹一页，系统会直接丢掉。
        .sheet(isPresented: $choosingPages, onDismiss: startExport) {
            if let request {
                PDFExportOptionsView(request, cancel: { choosingPages = false }, export: { pages in
                    chosen = Chosen(request: request, pages: pages)
                    choosingPages = false
                })
            }
        }
        .sheet(item: $ready, onDismiss: startOver) { file in
            MobilePDFExportSheet(file: file, startingFolder: lastFolder ?? pdf.access.url.deletingLastPathComponent(),
                                 isCurrent: { self.request?.isCurrent(in: pdf.session) == true }) { target, folder in
                lastFolder = folder
                saved = Saved(file: file, name: target.lastPathComponent, folder: WorkspaceStore.folderName(folder))
            }
        }
        .onChange(of: ObjectIdentifier(pdf.session)) { sourceReplaced() }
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
        if let saved {
            notice(String(localized: "Saved “\(saved.name)” in \(saved.folder)"), id: "pdf-saved") {
                ShareLink(item: saved.file.url) { Label(String(localized: "Share"), systemImage: "square.and.arrow.up") }
                Button(String(localized: "Dismiss"), systemImage: "xmark") { self.saved = nil }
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

    private func chooseExport(afterChange: Bool = false) {
        saved = nil
        request = PDFExportRequest(session: pdf.session, source: pdf.source, afterChange: afterChange)
        choosingPages = true
    }

    private func startExport() {
        guard let chosen else { return }
        self.chosen = nil
        run(String(localized: "Exporting…")) {
            let file = try await pdf.export(chosen.request, pages: chosen.pages)
            // 画的时候原文件变了：提示和页码说的都是旧的那份，让用户再确认一次。
            if chosen.request.isCurrent(in: pdf.session) { ready = file } else { chooseExport(afterChange: true) }
        }
    }

    /// 换了会话就是原文件变了。正在选页码的就地换成新的那份；已经画好还没存的作废重来。
    private func sourceReplaced() {
        if choosingPages {
            request = PDFExportRequest(session: pdf.session, source: pdf.source, afterChange: true)
        } else if ready != nil {
            startsOver = true
            ready = nil
        }
    }

    private func startOver() {
        guard startsOver else { return }
        startsOver = false
        chooseExport(afterChange: true)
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
