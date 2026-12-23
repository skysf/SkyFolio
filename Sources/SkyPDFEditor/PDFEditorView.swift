import SkyPDF
import SwiftUI

/// 三端共用的编辑界面：缩略图、页面画布、加文字、加图片、字号颜色、删除、导出。
/// 宽窗口缩略图在侧边，窄屏（iPhone）收起来。选图片和导出要用各端自己的面板，交给宿主。
public struct PDFEditorView: View {
    let session: PDFEditSession
    let chooseImage: () -> Void
    let export: () -> Void

    public init(session: PDFEditSession, chooseImage: @escaping () -> Void, export: @escaping () -> Void) {
        self.session = session
        self.chooseImage = chooseImage
        self.export = export
    }

    public var body: some View { EmptyView() } // 契约占位：共用界面那一路实现。
}

/// 选全部页面还是指定页码，并列出保不住的东西。
public struct PDFExportOptionsView: View {
    let pageCount: Int
    let losses: [PDFExportLoss]
    let cancel: () -> Void
    let export: ([Int]?) -> Void

    public init(pageCount: Int, losses: [PDFExportLoss], cancel: @escaping () -> Void, export: @escaping ([Int]?) -> Void) {
        self.pageCount = pageCount
        self.losses = losses
        self.cancel = cancel
        self.export = export
    }

    public var body: some View { EmptyView() } // 契约占位：共用界面那一路实现。
}
