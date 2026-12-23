import Darwin
import SkyDocs
import SkyFolioTheme
import SkyPDFEditor
import SkySheetFiles
import SwiftUI
import UniformTypeIdentifiers

/// 导出好的副本，放在临时目录，存到「文件」和分享都用它；没人用了就删。
final class ExportedPDF: Sendable, Identifiable {
    let url: URL
    var name: String { url.lastPathComponent }

    init(_ data: Data, name: String) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PDF Export \(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appendingPathComponent(name)
        try data.write(to: url, options: .withoutOverwriting)
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    /// 存进 folder，返回新文件的位置。只建新文件：重名就加 (2)、(3)，已有的文件一个都不会被盖，原 PDF 也在内。
    /// 不用系统的保存面板：它允许用户改成原文件的名字再点「替换」，我们拦不住。
    func save(in folder: URL) throws -> URL {
        let fm = FileManager.default
        // 先备一份完整的，再整份挪过去：空间不够时在这里就失败，不会在用户的文件夹里留下半个文件。
        let staged = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try fm.copyItem(at: url, to: staged)
        defer { try? fm.removeItem(at: staged) }
        let stem = url.deletingPathExtension().lastPathComponent
        for number in 1...10_000 {
            let target = folder.appendingPathComponent(number == 1 ? "\(stem).pdf" : "\(stem) (\(number)).pdf")
            var coordination: NSError?
            var result: Result<URL?, Error> = .failure(CocoaError(.fileWriteUnknown))
            NSFileCoordinator().coordinate(writingItemAt: target, options: [], error: &coordination) { destination in
                result = Result { try Self.place(staged, at: destination) ? destination : nil }
            }
            if let coordination { throw coordination }
            if let written = try result.get() { return written }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// 名字已经有人用了就返回 false，什么都不动。
    private static func place(_ staged: URL, at target: URL) throws -> Bool {
        // RENAME_EXCL：目标已经有东西就失败。查重名和放过去是同一步，中间别的程序插不进来。
        if renamex_np(staged.path, target.path, UInt32(RENAME_EXCL)) == 0 { return true }
        if errno == EEXIST { return false }
        // 外接硬盘、有的云盘不在同一个卷上，或者不支持这种改名：逐字节写成新文件，同样不许盖。
        do { try NewFile.write(Data(contentsOf: staged), to: target); return true } catch is NewFile.AlreadyExists { return false }
    }
}

/// 导出好以后问用户放哪里：存到「文件」里的一个文件夹，或者分享出去。有的云盘不让选文件夹，那就用分享。
struct MobilePDFExportSheet: View {
    let file: ExportedPDF
    /// 选文件夹时先打开哪里。
    let startingFolder: URL
    /// 原文件还是导出时的那一版。不是了就不存：宿主会收起这一页，让用户重新确认。
    let isCurrent: () -> Bool
    let saved: (URL, _ folder: URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var choosingFolder = false
    @State private var saving = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(String(localized: "PDF Ready")).font(.headline).foregroundStyle(FolioTheme.ink.color)
            Label(file.name, systemImage: "doc.richtext").foregroundStyle(FolioTheme.ink.color)
                .lineLimit(2).truncationMode(.middle)
            Text(problem ?? String(localized: "SkyFolio saves a new file and never replaces an existing one."))
                .font(.caption)
                .foregroundStyle(problem == nil ? FolioTheme.secondaryInk.color : FolioTheme.accent.color)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("pdf-save-message")
            HStack(spacing: 12) {
                Button(String(localized: "Cancel"), role: .cancel) { dismiss() }
                    .accessibilityIdentifier("pdf-save-cancel")
                Spacer(minLength: 0)
                ShareLink(item: file.url) { Label(String(localized: "Share"), systemImage: "square.and.arrow.up") }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("pdf-share")
                Button(String(localized: "Choose Folder…")) { if isCurrent() { choosingFolder = true } }
                    .modifier(PDFProminentButton())
                    .accessibilityIdentifier("pdf-choose-folder")
            }
            .controlSize(.large)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
        .padding(20)
        .frame(maxWidth: 480, maxHeight: .infinity, alignment: .top)
        .frame(maxWidth: .infinity)
        .background(FolioTheme.paper.color)
        .disabled(saving)
        .overlay { if saving { ProgressView() } }
        .interactiveDismissDisabled(saving)
        .presentationDetents([.height(230), .medium])
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder], onCompletion: save)
        .fileDialogDefaultDirectory(startingFolder)
    }

    private func save(_ result: Result<URL, Error>) {
        guard isCurrent() else { return }
        // 权限要在选择器的回调里就拿到，写完再放。
        let choice = result.map { DocumentFileAccess($0) }
        saving = true
        problem = nil
        Task {
            defer { saving = false }
            do {
                let folder = try choice.get(), file = file
                let target = try await Task.detached(priority: .userInitiated) { try file.save(in: folder.url) }.value
                saved(target, folder.url)
                dismiss()
            } catch where (error as? CocoaError)?.code == .userCancelled {
            } catch {
                problem = String(localized: "SkyFolio couldn’t save here. Choose another folder or use Share. \(error.localizedDescription)")
            }
        }
    }
}

extension WorkspaceStore {
    /// 给用户看的文件夹名。App 自己的文件夹和「我的 iPhone」在磁盘上叫别的名字。
    static func folderName(_ folder: URL) -> String {
        if canonicalPath(of: folder) == canonicalPath(of: .documentsDirectory) { return String(localized: "SkyFolio") }
        switch folder.lastPathComponent {
        case "File Provider Storage": return WorkspaceStorageKind.local.label
        case "com~apple~CloudDocs": return WorkspaceStorageKind.iCloud.label
        default: return (try? folder.resourceValues(forKeys: [.localizedNameKey]).localizedName) ?? folder.lastPathComponent
        }
    }
}
