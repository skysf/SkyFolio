import PhotosUI
import QuickLook
import SkyDocs
import SkyFolioTheme
import SkyOfficeEditor
import SkyRichText
import SkySheetFiles
import SkySlides
import SwiftUI
import UniformTypeIdentifiers

/// Word、PPT 的移动端宿主：页面和工具栏在三端共用的 OfficeEditorView，这里管预览和编辑的切换、选图片、关闭、版本历史和要用户决定的事。
struct MobileOfficeEditor<File: OfficeFile>: View {
    private enum Mode { case preview, edit }

    let document: MobileOffice<File>
    let open: (URL) -> Void
    let close: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var mode: Mode
    @State private var choosingImage = false
    @State private var choosingPhoto = false
    @State private var choosingFile = false
    @State private var photo: PhotosPickerItem?
    @State private var showConflict = false
    @State private var showClose = false
    @State private var showRecovery = false
    @State private var showHistory = false
    @State private var versions: [WorkbookHistory.Version] = []
    @State private var failure: String?

    init(document: MobileOffice<File>, open: @escaping (URL) -> Void, close: @escaping () -> Void) {
        self.document = document
        self.open = open
        self.close = close
        _mode = State(initialValue: document.startsEditing ? .edit : .preview)
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker(String(localized: "Document View"), selection: $mode) {
                Text(String(localized: "Preview")).tag(Mode.preview)
                Text(String(localized: "Edit")).tag(Mode.edit)
            }
            .pickerStyle(.segmented)
            .padding(8)
            .accessibilityIdentifier("\(File.tag)-mode")
            notices
            ZStack {
                // 编辑器一直留着：来回切换不丢光标和滚动位置。
                OfficeEditorView(editor: document.editor, chooseImage: { choosingImage = true })
                    .opacity(mode == .edit ? 1 : 0)
                    .allowsHitTesting(mode == .edit)
                    .accessibilityHidden(mode != .edit)
                if mode == .preview {
                    // 存过一次就重新读一次文件。
                    OfficeSystemPreview(access: document.access).id(document.savedCount).accessibilityIdentifier("\(File.tag)-preview")
                }
            }
        }
        .background(FolioTheme.paper.color)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(String(localized: "Close")) { requestClose() }.accessibilityIdentifier("close-document")
            }
            ToolbarItem(placement: .primaryAction) {
                Button(String(localized: "Version History"), systemImage: "clock.arrow.circlepath") {
                    versions = document.versions()
                    showHistory = true
                }
            }
        }
        .onAppear {
            showRecovery = document.recovery != nil
            Task { await document.resumeMonitoring() }
        }
        .onChange(of: mode) { _, mode in
            if mode == .edit { document.editor.page.focus() } else { hideKeyboard(); Task { _ = await document.finish() } }
        }
        .onDisappear {
            document.pauseMonitoring()
            document.saveInBackground()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                document.pauseMonitoring()
                document.saveInBackground()
            }
            if phase == .active { Task { await document.resumeMonitoring() } }
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { break }
                document.recoverIfNeeded()
            }
        }
        .alert(String(localized: "Add Picture"), isPresented: $choosingImage) {
            Button(String(localized: "Photo Library")) { choosingPhoto = true }
            Button(String(localized: "Files")) { choosingFile = true }
            Button(String(localized: "Cancel"), role: .cancel) {}
        }
        .photosPicker(isPresented: $choosingPhoto, selection: $photo, matching: .images, preferredItemEncoding: .current)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.image]) { result in
            if case .success(let url) = result { insert(EditorPicture.data(contentsOf: url)) }
        }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            Task { insert((try? await item.loadTransferable(type: Data.self)).flatMap(EditorPicture.prepared)) }
        }
        .alert(File.kind == .slides ? String(localized: "PowerPoint") : String(localized: "Word"), isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button(String(localized: "OK")) {}
        } message: { Text(failure ?? "") }
        .confirmationDialog(String(localized: "Another app changed this file"), isPresented: $showConflict, titleVisibility: .visible) {
            Button(String(localized: "Save a Copy")) { saveCopy() }
            if document.saver.conflict?.mayOverwrite == true {
                Button(String(localized: "Overwrite"), role: .destructive) { Task { await document.saver.overwrite() } }
            }
            Button(String(localized: "Reload"), role: .destructive) { Task { await document.reload(discarding: true) } }
            Button(String(localized: "Cancel"), role: .cancel) {}
        }
        .confirmationDialog(String(localized: "This document has unsaved changes"), isPresented: $showClose, titleVisibility: .visible) {
            Button(String(localized: "Keep Recovery Copy and Close")) {
                do { try document.writeRecovery(); close() } catch { failure = error.localizedDescription }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        }
        .confirmationDialog(String(localized: "Restore Unsaved Changes?"), isPresented: $showRecovery, titleVisibility: .visible) {
            Button(String(localized: "Restore a Copy")) {
                Task {
                    do { if let copy = try await document.openRecoveryCopy() { open(copy) } } catch { failure = error.localizedDescription }
                }
            }
            Button(String(localized: "Discard"), role: .destructive) { document.discardRecovery() }
            Button(String(localized: "Not Now"), role: .cancel) { document.deferRecovery() }
        }
        .sheet(isPresented: $showHistory) { history }
    }

    @ViewBuilder private var notices: some View {
        if let problem = document.saveProblem {
            HStack {
                Text(problem).font(.footnote)
                Spacer()
                if document.saver.conflict != nil {
                    Button(String(localized: "Resolve…")) { showConflict = true }
                } else if document.saver.hasPendingEdits, !document.saver.isSaving {
                    Button(String(localized: "Retry Save")) { Task { _ = await document.finish() } }
                }
            }
            .padding(8)
            .background(FolioTheme.peach.color.opacity(0.45))
        }
        if let copy = document.copyURL {
            ShareLink(item: copy) { Label(String(localized: "Share Saved Copy"), systemImage: "square.and.arrow.up") }.padding(6)
        }
    }

    private var history: some View {
        NavigationStack {
            List {
                if versions.isEmpty { Text(String(localized: "Versions appear here as you edit this document.")) }
                ForEach(versions) { version in
                    Button {
                        document.restore(version)
                        showHistory = false
                    } label: {
                        VStack(alignment: .leading) {
                            Text(version.title)
                            Text(version.date.formatted(date: .abbreviated, time: .standard)).font(.footnote)
                        }
                    }
                }
            }
            .navigationTitle(String(localized: "Version History"))
            .toolbar { Button(String(localized: "Done")) { showHistory = false } }
        }
    }

    private func insert(_ data: Data?) {
        guard let data else { failure = EditError.unsupportedImage.localizedDescription; return }
        document.editor.insertPicture(data)
    }

    private func saveCopy() {
        Task { do { try await document.saveLocalCopy() } catch { failure = error.localizedDescription } }
    }

    private func hideKeyboard() { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }

    private func requestClose() {
        hideKeyboard()
        Task {
            guard await document.takeInput() else {
                failure = String(localized: "Your last edit is still being processed. Wait a moment, then close the document again.")
                return
            }
            if await document.finish() { close() } else { showClose = true }
        }
    }
}

/// 系统的文档预览：版面最接近 Word、PowerPoint，只能看。
struct OfficeSystemPreview: UIViewControllerRepresentable {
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
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem { access.url as NSURL }
        nonisolated func previewController(_ controller: QLPreviewController, editingModeFor previewItem: any QLPreviewItem) -> QLPreviewItemEditingMode { .disabled }
    }
}
