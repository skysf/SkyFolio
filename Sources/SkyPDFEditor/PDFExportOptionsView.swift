import SkyFolioTheme
import SkyPDF
import SwiftUI

/// 选全部页面还是指定页码，并列出保不住的东西。可以直接放进 `.sheet`，取消和导出按钮都在里面。
public struct PDFExportOptionsView: View {
    let pageCount: Int
    let losses: [PDFExportLoss]
    let cancel: () -> Void
    let export: ([Int]?) -> Void
    @State private var allPages = true
    @State private var ranges = ""
    @FocusState private var typing: Bool

    public init(pageCount: Int, losses: [PDFExportLoss], cancel: @escaping () -> Void, export: @escaping ([Int]?) -> Void) {
        self.pageCount = pageCount
        self.losses = losses
        self.cancel = cancel
        self.export = export
    }

    private var pages: [Int]? { PDFPageRanges.parse(ranges, pageCount: pageCount) }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(String(localized: "Export PDF")).font(.headline).foregroundStyle(FolioTheme.ink.color)
            VStack(alignment: .leading, spacing: 10) {
                choice(String(localized: "All pages (\(pageCount))"), selected: allPages) {
                    allPages = true
                    typing = false
                }
                .accessibilityIdentifier("pdf-export-all")
                HStack(spacing: 8) {
                    choice(String(localized: "Pages"), selected: !allPages) {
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
            ForEach(losses, id: \.self) { loss in
                Label(Self.explanation(loss), systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(FolioTheme.ink.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("pdf-export-loss-\(loss.rawValue)")
            }
            HStack {
                Spacer()
                Button(String(localized: "Cancel"), role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("pdf-export-cancel")
                Button(String(localized: "Export…")) { export(allPages ? nil : pages) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(FolioTheme.accent.color)
                    .disabled(!allPages && pages == nil)
                    .accessibilityIdentifier("pdf-export-confirm")
            }
            #if os(iOS)
            .controlSize(.large)
            #endif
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
        }
    }

    private func choice(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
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
