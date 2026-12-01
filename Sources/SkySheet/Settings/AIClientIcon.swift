import AppKit
import SkyFolioTheme
import SwiftUI

/// 直接从本机已安装应用读取真实 macOS App 图标，不手绘仿冒品牌图标；未安装时退回简洁的系统 SF Symbol。
@MainActor
enum AIClientIcons {
    private static var cache: [AIClientKind: NSImage?] = [:]

    static func installedAppIcon(for kind: AIClientKind) -> NSImage? {
        if let cached = cache[kind] { return cached }
        let icon = findAppURL(for: kind).map { NSWorkspace.shared.icon(forFile: $0.path) }
        cache[kind] = icon
        return icon
    }

    static func clearCache() {
        cache.removeAll()
    }

    private static func findAppURL(for kind: AIClientKind) -> URL? {
        for bundleID in kind.bundleIdentifiers {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                return url
            }
        }
        let homes = [URL(fileURLWithPath: "/Applications", isDirectory: true),
                     FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)]
        for root in homes {
            for name in kind.applicationNames {
                let candidate = root.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }
}

/// 列表与侧边栏共用的客户端图标视图：有本机真实 App 图标就原样展示，否则显示克制的系统符号。
struct AIClientIconView: View {
    let kind: AIClientKind
    let size: CGFloat

    var body: some View {
        if let image = AIClientIcons.installedAppIcon(for: kind) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                    .fill(FolioTheme.header.color)
                    .overlay(
                        RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                            .strokeBorder(FolioTheme.rule.color.opacity(0.6), lineWidth: 0.75)
                    )
                Image(systemName: kind.fallbackSymbol)
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(FolioTheme.ink.color)
            }
            .frame(width: size, height: size)
        }
    }
}
