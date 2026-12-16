import Foundation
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
    private var pageHTML: String?
    private var restoredWebContent = false
    private var ready = false
    private var readBlocks: Set<String> = []
    private var changedBlocks: Set<String> = []
    private var selected: String?
    private var scrollTarget: String?
    private var scrollAlignment = "center"
    public private(set) var visibleBlock: String?
    public var onVisibleBlock: ((String) -> Void)?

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
        configuration.userContentController.add(PreviewScrollMessages(self), contentWorld: .defaultClient, name: "skyfolioScroll")
    }

    public func load(_ content: MarkdownDocumentContent, from url: URL, preservingBlock block: String? = nil) {
        sourceURL = url
        images.reset(source: url, paths: content.images)
        links = content.links
        selected = nil
        readBlocks = []
        changedBlocks = []
        visibleBlock = block
        scrollTarget = block
        scrollAlignment = "start"
        pageHTML = Self.page(content.bodyHTML)
        restoredWebContent = false
        loadPage()
    }

    public func showUnavailable(from url: URL) {
        sourceURL = url
        images.reset(source: url, paths: [:])
        links = [:]
        selected = nil
        scrollTarget = nil
        visibleBlock = nil
        let message = String(localized: "Preview is unavailable for this Markdown. You can keep editing in Source.")
        pageHTML = Self.page("<p>\(message)</p>")
        loadPage()
    }

    public func relocate(to url: URL) {
        sourceURL = url
        images.relocate(to: url)
        scrollTarget = selected
        loadPage()
    }

    private func loadPage() {
        guard let pageHTML else { return }
        ready = false
        navigation = view.loadHTMLString(pageHTML, baseURL: nil)
    }

    public func markRead(_ ids: Set<String>) {
        readBlocks = ids
        updateMarks()
    }

    public func markChanged(_ ids: Set<String>) {
        guard changedBlocks != ids else { return }
        changedBlocks = ids
        updateMarks()
    }

    public func show(_ id: String) {
        selected = id
        scrollTarget = id
        scrollAlignment = "center"
        updateMarks()
    }

    public func scroll(to id: String) {
        visibleBlock = id
        scrollTarget = id
        scrollAlignment = "start"
        updateMarks()
    }

    public struct Position: Sendable {
        public let block: String?
        public let selectedBlocks: [String]
        public let selectedText: String

        public init(block: String?, selectedBlocks: [String], selectedText: String) {
            self.block = block
            self.selectedBlocks = selectedBlocks
            self.selectedText = selectedText
        }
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
        view.callAsyncJavaScript("""
            let scheduled = false;
            let last = null;
            function report() {
                scheduled = false;
                const first = [...document.querySelectorAll("[data-block]")]
                    .find(block => block.getBoundingClientRect().bottom > 0);
                const id = first?.dataset.block;
                if (id && id !== last) {
                    last = id;
                    window.webkit.messageHandlers.skyfolioScroll.postMessage({ id,
                        synced: performance.now() < (window.skyfolioScrollUntil || 0) });
                }
            }
            window.addEventListener("scroll", () => {
                if (!scheduled) { scheduled = true; requestAnimationFrame(report); }
            }, {passive: true});
            """, arguments: [:], in: nil, in: .defaultClient, completionHandler: nil)
        updateMarks()
        updateImages()
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        guard !restoredWebContent else { return }
        restoredWebContent = true
        scrollTarget = selected
        loadPage()
    }

    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if url.scheme == "about", url.absoluteString.hasPrefix("about:blank") {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        guard action.navigationType == .linkActivated, url.host == "document" else { return }
        let slot = url.lastPathComponent
        if url.scheme == "skyfolio-image-link", images.request(slot) {
            updateImages(requested: slot)
            return
        }
        guard url.scheme == "skyfolio-link", let destination = links[slot],
              let parsed = URLComponents(string: destination, encodingInvalidCharacters: true) else { return }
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

    private func updateImages(requested: String? = nil) {
        view.callAsyncJavaScript("""
            for (const node of document.querySelectorAll(".local-image")) {
                const img = node.querySelector("img");
                if (!img) continue;
                if (img.complete && img.naturalWidth) img.dataset.ready = "true";
                if (node.dataset.block === requested && !img.naturalWidth) {
                    img.addEventListener("load", () => { img.dataset.ready = "true"; }, {once: true});
                    img.src = img.src.split("?")[0] + "?requested=1";
                }
            }
            """, arguments: ["requested": requested as Any? ?? NSNull()], in: nil, in: .defaultClient, completionHandler: nil)
    }

    private func updateMarks() {
        guard ready else { return }
        // 只在应用的脚本域执行，页面的脚本和事件处理属性仍禁用。
        let arguments: [String: Any] = ["readBlocks": Array(readBlocks), "changedBlocks": Array(changedBlocks), "selected": selected as Any? ?? NSNull(),
                                      "target": scrollTarget as Any? ?? NSNull(), "alignment": scrollAlignment]
        scrollTarget = nil
        view.callAsyncJavaScript("""
            const read = new Set(readBlocks);
            const changed = new Set(changedBlocks);
            for (const block of document.querySelectorAll("[data-block]")) {
                const id = block.dataset.block;
                block.classList.toggle("ai-read", read.has(id));
                block.classList.toggle("ai-changed", changed.has(id));
                block.classList.toggle("ai-selected", id === selected);
                if (id === target) {
                    window.skyfolioScrollUntil = performance.now() + 100;
                    block.scrollIntoView({block: alignment});
                }
            }
            """, arguments: arguments, in: nil, in: .defaultClient, completionHandler: nil)
    }

    fileprivate func receiveScroll(_ body: Any) {
        guard ready, let fields = body as? [String: Any], let id = fields["id"] as? String else { return }
        visibleBlock = id
        if fields["synced"] as? Bool != true { onVisibleBlock?(id) }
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
        img{max-width:100%;height:auto} .image-placeholder,[data-image-fallback]{background:var(--panel);padding:2px 5px}
        .local-image img{display:none}
        .local-image img[data-ready="true"]{display:inline}
        .local-image img[data-ready="true"]+[data-image-fallback]{display:none}
        .footnotes{border-top:1px solid var(--muted);margin-top:30px;padding-top:10px;font-size:.93em}
        .note-number{float:inline-start;margin-inline-end:.6em}
        [data-block]{scroll-margin:20px}
        .ai-read{box-shadow:-3px 0 var(--read)} .ai-selected{outline:2px solid var(--read);outline-offset:3px}
        .ai-changed{background-color:rgba(175,82,222,.16)}
        </style></head><body>\(body)</body></html>
        """
    }
}

@MainActor
private final class PreviewScrollMessages: NSObject, WKScriptMessageHandler {
    private weak var preview: MarkdownPreview?

    init(_ preview: MarkdownPreview) { self.preview = preview }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame else { return }
        preview?.receiveScroll(message.body)
    }
}
