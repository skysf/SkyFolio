import SkyFolioTheme
import SwiftUI

/// 主按钮：朱红底、白字。深色外观下底色变成浅桃色，白字几乎看不见，字换成深棕。
public struct PDFProminentButton: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme

    /// 字的颜色，和 FolioTheme.accent 的对比度都过 4.5:1（自检会算）。
    public static func labelColor(dark: Bool) -> FolioNativeColor { dark ? FolioTheme.paper.dark : .white }

    public init() {}

    public func body(content: Content) -> some View {
        content
            .buttonStyle(.borderedProminent)
            .tint(FolioTheme.accent.color)
            #if os(iOS)
            // 工具栏给图标设了墨水色，这里不写明，按钮的字也跟着变成深蓝，在红底上看不清。灰掉的时候用系统的样子。
            // Mac 不写：窗口不在前台时，系统把按钮换成浅底深字，写死白字反而看不见。
            .foregroundStyle(isEnabled ? AnyShapeStyle(Color(uiColor: Self.labelColor(dark: scheme == .dark))) : AnyShapeStyle(.secondary))
            #endif
    }
}
