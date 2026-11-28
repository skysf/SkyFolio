import Foundation
import ImageIO
import UniformTypeIdentifiers
import WebKit
import SkyDocs
import SkyMarkdown
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
public final class MarkdownPreview: NSObject, WKNavigationDelegate {
    public let view: WKWebView
    private let images: PreviewImages
    private let openDocument: (URL) -> Void
    private var sourceURL: URL?
    private var links: [String: String] = [:]
    private var navigation: WKNavigation?
    private var ready = false
    private var readBlocks: Set<String> = []
    private var selected: String?
    private var scrollTarget: String?

    public init(openDocument: @escaping (URL) -> Void) {
        self.openDocument = openDocument
        images = PreviewImages()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(images, forURLScheme: "skyfolio-image")
        view = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        view.navigationDelegate = self
    }

    public func load(_ content: MarkdownDocumentContent, from url: URL) {
        sourceURL = url
        images.sourceURL = url
        images.paths = content.images
        links = content.links
        ready = false
        selected = nil
        readBlocks = []
        scrollTarget = nil
        navigation = view.loadHTMLString(Self.page(content.bodyHTML), baseURL: nil)
    }

    public func markRead(_ ids: Set<String>) {
        readBlocks = ids
        updateMarks()
    }

    public func show(_ id: String) {
        selected = id
        scrollTarget = id
        updateMarks()
    }

    public struct Position: Sendable {
        public let block: String?
        public let selectedBlocks: [String]
        public let selectedText: String
    }

    public func position() async -> Position? {
        guard ready else { return nil }
        let script = """
            const s = window.getSelection();
            const text = s ? s.toString().slice(0, 200) : "";
            const blocks = document.querySelectorAll("[data-block]");
            const selection = [];
            let visible = null;
            for (const block of blocks) {
                if (!visible && block.getBoundingClientRect().bottom > 0) visible = block.dataset.block;
                if (text && selection.length < 40 && s.containsNode(block, true)) selection.push(block.dataset.block);
            }
            return { visible, selection, text };
            """
        guard let value = try? await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .defaultClient),
              let object = value as? [String: Any] else { return nil }
        return Position(block: object["visible"] as? String, selectedBlocks: object["selection"] as? [String] ?? [],
                        selectedText: object["text"] as? String ?? "")
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === self.navigation else { return }
        ready = true
        updateMarks()
    }

    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if url.scheme == "about", url.absoluteString.hasPrefix("about:blank") {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        guard action.navigationType == .linkActivated, url.scheme == "skyfolio-link", url.host == "document",
              let destination = links[url.lastPathComponent], let parsed = URLComponents(string: destination) else { return }
        if let scheme = parsed.scheme?.lowercased(), ["http", "https"].contains(scheme),
           parsed.host?.isEmpty == false, let external = parsed.url {
            #if os(macOS)
            NSWorkspace.shared.open(external)
            #else
            UIApplication.shared.open(external)
            #endif
        } else if let sourceURL, let relative = PreviewPath.resolve(destination, relativeTo: sourceURL),
                  DocumentKind(url: relative) == .markdown {
            openDocument(relative)
        }
    }

    private func updateMarks() {
        guard ready else { return }
        // 只在应用的脚本域执行，页面的脚本和事件处理属性仍禁用。
        let arguments: [String: Any] = ["readBlocks": Array(readBlocks), "selected": selected as Any? ?? NSNull(),
                                      "target": scrollTarget as Any? ?? NSNull()]
        scrollTarget = nil
        view.callAsyncJavaScript("""
            const read = new Set(readBlocks);
            for (const block of document.querySelectorAll("[data-block]")) {
                const id = block.dataset.block;
                block.classList.toggle("ai-read", read.has(id));
                block.classList.toggle("ai-selected", id === selected);
                if (id === target) block.scrollIntoView({block: "center"});
            }
            """, arguments: arguments, in: nil, in: .defaultClient, completionHandler: nil)
    }

    private static func page(_ body: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src skyfolio-image:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
        <style>
        :root{color-scheme:light dark;font:-apple-system-body;--muted:#8e8e93;--read:#b899dd;--panel:rgba(142,142,147,.12)}
        body{margin:0;padding:28px max(24px,calc((100vw - 760px)/2)) 48px;line-height:1.65;overflow-wrap:anywhere;color:CanvasText;background:Canvas}
        h1,h2,h3,h4,h5,h6{line-height:1.25;margin:1.45em 0 .55em} body>:first-child{margin-top:0}
        a{color:LinkText} p{margin:.65em 0} li>p{margin:.15em 0}
        blockquote{border-inline-start:3px solid var(--muted);padding-inline-start:14px;margin-inline:0;color:GrayText}
        pre,code{font-family:ui-monospace,monospace;background:var(--panel);border-radius:5px}
        code{padding:2px 4px} pre{overflow:auto;padding:12px;overflow-wrap:normal}
        pre code{padding:0;background:none}
        .table-scroll{overflow-x:auto} table{border-collapse:collapse;min-width:min(320px,100%)}
        th,td{border:1px solid var(--muted);padding:6px 10px;min-width:3em}
        th{background:var(--panel)} .align-left{text-align:left} .align-right{text-align:right} .align-center{text-align:center}
        img{max-width:100%;height:auto} .image-placeholder{background:var(--panel);padding:2px 5px}
        .footnotes{border-top:1px solid var(--muted);margin-top:30px;padding-top:10px;font-size:.93em}
        .note-number{float:inline-start;margin-inline-end:.6em}
        [data-block]{scroll-margin:20px}
        .ai-read{box-shadow:-3px 0 var(--read)} .ai-selected{outline:2px solid var(--read);outline-offset:3px}
        </style></head><body>\(body)</body></html>
        """
    }
}

private enum PreviewPath {
    static func resolve(_ value: String, relativeTo document: URL) -> URL? {
        guard let parsed = URLComponents(string: value), parsed.scheme == nil, parsed.host == nil,
              !parsed.path.isEmpty, !parsed.path.hasPrefix("/"), !parsed.path.contains("\0") else { return nil }
        return document.deletingLastPathComponent().appendingPathComponent(parsed.path).standardizedFileURL
    }
}

@MainActor
private final class PreviewImages: NSObject, WKURLSchemeHandler {
    var sourceURL: URL?
    var paths: [String: String] = [:]

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let request = task.request.url, request.host == "local", let sourceURL,
              let value = paths[request.lastPathComponent], let url = PreviewPath.resolve(value, relativeTo: sourceURL),
              let bytes = try? DocumentBytes.read(url.resolvingSymlinksInPath(), limit: 8 * 1024 * 1024),
              let image = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(image), let type = UTType(identifier as String),
              [UTType.png, .jpeg, .gif, .webP, .heic, .tiff, .bmp].contains(type),
              let mime = type.preferredMIMEType else {
            task.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        task.didReceive(URLResponse(url: request, mimeType: mime, expectedContentLength: bytes.count, textEncodingName: nil))
        task.didReceive(bytes)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}
