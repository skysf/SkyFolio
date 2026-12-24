import AppKit
import Observation
import Quartz
import SkyDocs
import SkyFolioTheme
import SwiftUI

/// Word、PPT 标签页里编辑器以外的状态。
@MainActor
@Observable
final class OfficeTabModel {
    enum Mode { case preview, edit }

    @ObservationIgnored private(set) weak var document: OfficeDocument?
    @ObservationIgnored let content: any AnyOfficeContent
    var mode = Mode.preview
    var saveProblem: String?
    /// 文件写回过了，系统预览还是旧的。
    var previewIsStale = false
    var banner: String?
    var canUndoRound = true

    init(document: OfficeDocument, content: any AnyOfficeContent) {
        self.document = document
        self.content = content
    }

    func setMode(_ next: Mode) {
        guard next != mode else { return }
        // 系统预览看的是磁盘上的文件，先把改动写进去。
        if next == .preview { document?.commitInput(); document?.saving?.flush() }
        mode = next
        if next == .edit { content.page.focus() }
    }
}

@MainActor
final class OfficeViewController: NSViewController {
    let tab: OfficeTabModel

    init(tab: OfficeTabModel) {
        self.tab = tab
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let content = NSHostingView(rootView: OfficeTabView(tab: tab))
        // 大小听窗口的，道理同 PDFViewController。
        content.sizingOptions = []
        view = content
    }
}

private struct OfficeTabView: View {
    @Bindable var tab: OfficeTabModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("", selection: Binding(get: { tab.mode }, set: { tab.setMode($0) })) {
                    Text(String(localized: "Preview")).tag(OfficeTabModel.Mode.preview)
                    Text(String(localized: "Edit")).tag(OfficeTabModel.Mode.edit)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier(tab.document?.kind == .slides ? "slides-mode" : "word-mode")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            FolioTheme.rule.color.frame(height: 0.5)
            if let problem = tab.saveProblem {
                strip(problem) { Button(String(localized: "Resolve Save Issue…")) { tab.document?.resolveSaveIssue() } }
            }
            if let banner = tab.banner {
                strip(banner) { Button(String(localized: "Undo This Round")) { tab.document?.undoAIFromBanner() }.disabled(!tab.canUndoRound) }
            }
            // 编辑器一直留着：来回切换不丢光标和滚动位置。
            ZStack {
                tab.content.editorView(chooseImage: { tab.document?.chooseImage() })
                    .opacity(tab.mode == .edit ? 1 : 0)
                    .allowsHitTesting(tab.mode == .edit)
                    .accessibilityHidden(tab.mode != .edit)
                if tab.mode == .preview { SystemPreview(tab: tab) }
            }
        }
    }

    private func strip(_ text: String, @ViewBuilder button: () -> some View) -> some View {
        HStack(spacing: 10) {
            Text(text).font(.callout)
            Spacer(minLength: 8)
            button().controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(FolioTheme.peach.color.opacity(0.45))
    }
}

/// 系统的 Quick Look：版面最接近 Word、PowerPoint，只能看。
private struct SystemPreview: NSViewRepresentable {
    let tab: OfficeTabModel

    func makeNSView(context: Context) -> NSView {
        guard let preview = QLPreviewView(frame: .zero, style: .normal) else {
            return NSTextField(labelWithString: String(localized: "The system preview is unavailable."))
        }
        preview.autostarts = true
        preview.previewItem = tab.document?.fileURL as NSURL?
        Task { tab.previewIsStale = false }
        return preview
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard tab.previewIsStale, let preview = view as? QLPreviewView else { return }
        if preview.previewItem?.previewItemURL != tab.document?.fileURL { preview.previewItem = tab.document?.fileURL as NSURL? } else { preview.refreshPreviewItem() }
        Task { tab.previewIsStale = false }
    }
}
