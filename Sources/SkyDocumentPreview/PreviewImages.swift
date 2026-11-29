import Foundation
import ImageIO
import UniformTypeIdentifiers
import WebKit
import SkyDocs

enum PreviewPath {
    static func resolve(_ value: String, relativeTo document: URL) -> URL? {
        guard let parsed = URLComponents(string: value, encodingInvalidCharacters: true),
              parsed.scheme == nil, parsed.host == nil, !parsed.path.isEmpty,
              !parsed.path.hasPrefix("/"), !parsed.path.contains("\0") else { return nil }
        return document.deletingLastPathComponent().appendingPathComponent(parsed.path).standardizedFileURL
    }

    static func isInside(_ target: URL, folder: URL) -> Bool {
        let root = folder.pathComponents
        let path = target.pathComponents
        return path.count > root.count && path.starts(with: root)
    }
}

@MainActor
final class PreviewImages: NSObject, WKURLSchemeHandler {
    private struct Image: Sendable {
        let bytes: Data
        let mime: String
    }

    private var sourceURL: URL?
    private var paths: [String: String] = [:]
    private var requested: Set<String> = []
    private var active: [ObjectIdentifier: Task<Void, Never>] = [:]

    func reset(source: URL, paths: [String: String]) {
        self.paths = paths
        relocate(to: source)
    }

    func relocate(to url: URL) {
        sourceURL = url
        requested = []
        active.values.forEach { $0.cancel() }
        active = [:]
    }

    func request(_ id: String) -> Bool {
        guard paths[id] != nil else { return false }
        requested.insert(id)
        return true
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let request = task.request.url, request.host == "local", let sourceURL,
              let value = paths[request.lastPathComponent], let url = PreviewPath.resolve(value, relativeTo: sourceURL) else {
            task.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        let folder = sourceURL.deletingLastPathComponent()
        let explicit = requested.contains(request.lastPathComponent) && request.query == "requested=1"
        let key = ObjectIdentifier(task as AnyObject)
        let loader = Task.detached(priority: .utility) { Self.readImage(url, folder: folder, explicit: explicit) }
        active[key] = Task { @MainActor [weak self] in
            let image = await withTaskCancellationHandler { await loader.value } onCancel: { loader.cancel() }
            guard !Task.isCancelled, self?.active.removeValue(forKey: key) != nil else { return }
            guard let image else {
                task.didFailWithError(URLError(.resourceUnavailable))
                return
            }
            task.didReceive(URLResponse(url: request, mimeType: image.mime, expectedContentLength: image.bytes.count, textEncodingName: nil))
            task.didReceive(image.bytes)
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        active.removeValue(forKey: ObjectIdentifier(task as AnyObject))?.cancel()
    }

    private nonisolated static func readImage(_ url: URL, folder: URL, explicit: Bool) -> Image? {
        let resolved = url.resolvingSymlinksInPath()
        // 文稿打开时只读同目录树的图片。跨目录的相对路径保留，由读者点图后单独加载。
        guard !Task.isCancelled, explicit || PreviewPath.isInside(resolved, folder: folder.resolvingSymlinksInPath()),
              let bytes = try? DocumentBytes.read(resolved, limit: 8 * 1024 * 1024), !Task.isCancelled,
              let image = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(image), let type = UTType(identifier as String),
              [UTType.png, .jpeg, .gif, .webP, .heic, .tiff, .bmp].contains(type),
              let mime = type.preferredMIMEType,
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              width > 0, height > 0, width <= 32_000_000 / height else { return nil }
        return Image(bytes: bytes, mime: mime)
    }
}
