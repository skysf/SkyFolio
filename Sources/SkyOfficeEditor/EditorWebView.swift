import Foundation
import ImageIO
import UniformTypeIdentifiers
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 撤销归编辑会话管。系统往网页里写字时也会登记自己的撤销，那只会退网页、不退文档，所以一概不收；
/// 菜单、三指轻扫、摇一摇来问的时候，转给会话。
@MainActor
protocol EditorUndoTarget: AnyObject {
    var undoTitle: String? { get }
    var redoTitle: String? { get }
    func undo()
    func redo()
}

final class EditorUndoManager: UndoManager {
    weak var target: (any EditorUndoTarget)?

    override func registerUndo(withTarget target: Any, selector: Selector, object: Any?) {}
    override func prepare(withInvocationTarget target: Any) -> Any { IgnoredInvocations() }
    override var canUndo: Bool { MainActor.assumeIsolated { target?.undoTitle != nil } }
    override var canRedo: Bool { MainActor.assumeIsolated { target?.redoTitle != nil } }
    override var undoActionName: String { MainActor.assumeIsolated { target?.undoTitle ?? "" } }
    override var redoActionName: String { MainActor.assumeIsolated { target?.redoTitle ?? "" } }
    override func undo() { MainActor.assumeIsolated { target?.undo() } }
    override func redo() { MainActor.assumeIsolated { target?.redo() } }

    /// `prepare(withInvocationTarget:)` 之后随便调什么都当没听见。
    private final class IgnoredInvocations: NSObject {
        override func responds(to selector: Selector!) -> Bool { true }
        override class func resolveInstanceMethod(_ selector: Selector!) -> Bool {
            let nothing: @convention(block) (AnyObject) -> Void = { _ in }
            return class_addMethod(self, selector, imp_implementationWithBlock(nothing), "v@:")
        }
    }
}

public final class EditorWebView: WKWebView {
    let editorUndo = EditorUndoManager()
    override public var undoManager: UndoManager? { editorUndo }

    #if os(macOS)
    /// 右键菜单多加几项（表格的行列）。
    var extraMenuItems: (() -> [NSMenuItem])?

    @objc func undo(_ sender: Any?) { editorUndo.undo() }
    @objc func redo(_ sender: Any?) { editorUndo.redo() }

    override public func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)):
            (item as? NSMenuItem)?.title = editorUndo.canUndo ? String(localized: "Undo \(editorUndo.undoActionName)") : String(localized: "Undo")
            return editorUndo.canUndo
        case #selector(redo(_:)):
            (item as? NSMenuItem)?.title = editorUndo.canRedo ? String(localized: "Redo \(editorUndo.redoActionName)") : String(localized: "Redo")
            return editorUndo.canRedo
        default: return super.validateUserInterfaceItem(item)
        }
    }

    /// 拖文件进窗口是打开文件，不是贴进网页。
    override public func registerForDraggedTypes(_ types: [NSPasteboard.PasteboardType]) {}

    /// 系统的右键菜单里有「重新载入」这类只对网页有意义的。
    override public func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        let unwanted = ["Reload", "GoBack", "GoForward", "OpenLink", "OpenLinkInNewWindow", "DownloadLinkedFile", "DownloadImage", "OpenImageInNewWindow", "CopyLink", "ShareMenu"]
        for item in menu.items where unwanted.contains(where: { item.identifier?.rawValue == "WKMenuItemIdentifier" + $0 }) { menu.removeItem(item) }
        let extra = extraMenuItems?() ?? []
        if !extra.isEmpty { menu.insertItem(.separator(), at: 0) }
        for item in extra.reversed() { menu.insertItem(item, at: 0) }
        while menu.items.last?.isSeparatorItem == true { menu.items.removeLast() }
    }
    #endif
}

/// 编辑页面的网页那一半：装页面、收发消息、给图片。不认识 Word，换成 PPT 也用它。
@MainActor
public final class EditorPage: NSObject, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
    public let view: EditorWebView
    private let images: EditorImages
    private let shell: String
    private let script: String
    private let content: () -> (html: String, isEditable: Bool)
    private let handle: ([String: Any]) -> [String: Any]
    private var navigation: WKNavigation?
    private var hasRestarted = false
    /// 页面装好之前要做的事先记着。
    private var waiting: [() -> Void] = []
    public private(set) var isReady = false

    init(shell: String, script: String, image: @escaping (_ relationship: String, _ part: String) -> Data?, content: @escaping () -> (html: String, isEditable: Bool),
         handle: @escaping ([String: Any]) -> [String: Any]) {
        self.shell = shell
        self.script = script
        self.content = content
        self.handle = handle
        images = EditorImages(image)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // 文档里的脚本一律不跑；页面自己的脚本在 App 的脚本域里，不受这个开关影响。
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(images, forURLScheme: "skyfolio-part")
        view = EditorWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        super.init()
        view.navigationDelegate = self
        view.allowsBackForwardNavigationGestures = false
        configuration.userContentController.addScriptMessageHandler(WeakHandler(self), contentWorld: .defaultClient, name: "skyfolioEditor")
        #if os(iOS)
        view.scrollView.keyboardDismissMode = .interactive
        #endif
        load()
    }

    private func load() {
        isReady = false
        navigation = view.loadHTMLString(shell, baseURL: nil)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === self.navigation else { return }
        view.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self] _ in
            guard let self else { return }
            isReady = true
            reload()
            let jobs = waiting
            waiting = []
            for job in jobs { job() }
        }
    }

    /// 网页进程被系统收走了（内存紧张）：文档还在我们手里，重新画一遍。连着两次就不再试。
    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !hasRestarted else { return }
        hasRestarted = true
        load()
        waiting.append { [weak self] in self?.hasRestarted = false }
    }

    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url?.absoluteString.hasPrefix("about:blank") == true ? .allow : .cancel)
    }

    /// 整页换成现在的内容。
    public func reload() {
        let (html, isEditable) = content()
        call("skyfolio.load(html, editable)", ["html": html, "editable": isEditable])
    }

    func apply(_ update: [String: Any]) { call("skyfolio.apply(update)", ["update": update]) }

    public func mark(read: Set<Int>, changed: Set<Int>, selected: Int?) {
        call("skyfolio.mark(marks)", ["marks": ["read": Array(read), "changed": Array(changed), "selected": selected as Any? ?? NSNull()] as [String: Any]])
    }

    public func show(_ element: Int, at alignment: String = "center") { call("skyfolio.show(k, block)", ["k": element, "block": alignment]) }
    public func setEditable(_ isEditable: Bool) { call("skyfolio.setEditable(on)", ["on": isEditable]) }

    public func focus() {
        #if os(macOS)
        view.window?.makeFirstResponder(view)
        #else
        view.becomeFirstResponder()
        #endif
        call("skyfolio.focus()", [:])
    }

    /// 键盘上的事由工具栏发起（缩进、表格里换格）。
    public func command(_ name: String, _ extra: [String: Any] = [:]) { call("skyfolio.command(name, extra)", ["name": name, "extra": extra]) }

    /// 最后敲的几个字、还排着队的回车都交过来了才返回真。最多等两秒；正在用输入法拼字、网页没反应时返回 false。
    public func flush() async -> Bool {
        guard isReady else { return true }
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            let done = try? await view.callAsyncJavaScript("return skyfolio.flush()", arguments: [:], in: nil, contentWorld: .defaultClient) as? Bool
            if done != false { return true }
            try? await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        return false
    }

    #if os(macOS)
    /// 同上，当场等到。关窗、退出时系统要一个马上的答复，只能转着主循环等。
    /// 用回调不用 await：主线程正在执行的这一步没完，后面的异步任务都排不上，网页的回话不受影响。
    public func settle() -> Bool {
        guard isReady else { return true }
        let deadline = Date(timeIntervalSinceNow: 2)
        repeat {
            var done: Bool?
            view.evaluateJavaScript("skyfolio.flush()", in: nil, in: .defaultClient) { done = (try? $0.get()) as? Bool ?? true }
            while done == nil, Date() < deadline { RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
            if done == true { return true }
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
        } while Date() < deadline
        return false
    }
    #endif

    public struct Position: Sendable {
        public let visible: Int?
        public let paragraphs: (start: Int, end: Int)?
        public let text: String
    }

    public func position() async -> Position? {
        guard isReady, let value = try? await view.callAsyncJavaScript("return skyfolio.position()", arguments: [:], in: nil, contentWorld: .defaultClient) as? [String: Any]
        else { return nil }
        let range = value["range"] as? [String: Any]
        let start = (range?["start"] as? [Int])?.first, end = (range?["end"] as? [Int])?.first
        return Position(visible: value["visible"] as? Int, paragraphs: start.flatMap { start in end.map { (start, $0) } }, text: value["text"] as? String ?? "")
    }

    private func call(_ script: String, _ arguments: [String: Any]) {
        guard isReady else {
            waiting.append { [weak self] in self?.call(script, arguments) }
            return
        }
        view.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .defaultClient, completionHandler: nil)
    }

    public func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                      replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return replyHandler(nil, "unexpected") }
        replyHandler(handle(body), nil)
    }

    /// 网页的配置会一直抓着处理消息的对象，中间隔一层，页面才放得掉。
    private final class WeakHandler: NSObject, WKScriptMessageHandlerWithReply {
        private weak var page: EditorPage?
        init(_ page: EditorPage) { self.page = page }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
            guard let page else { return replyHandler(nil, "closed") }
            page.userContentController(controller, didReceive: message, replyHandler: replyHandler)
        }
    }
}

/// 文档里的图片：`skyfolio-part://part/<部件名的十六进制>/<关系编号>`。只从文档的包里取，不碰磁盘和网络。
@MainActor
private final class EditorImages: NSObject, WKURLSchemeHandler {
    private let image: (String, String) -> Data?

    init(_ image: @escaping (String, String) -> Data?) { self.image = image }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, url.pathComponents.count == 3, let part = Self.decoded(url.pathComponents[1]) else {
            return task.didFailWithError(URLError(.badURL))
        }
        let (bytes, mime) = Self.shown(image(url.pathComponents[2], part))
        task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: bytes.count, textEncodingName: nil))
        task.didReceive(bytes)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    private static func decoded(_ hex: String) -> String? {
        guard hex.count.isMultiple(of: 2), hex.count < 2_000 else { return nil }
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return String(validating: bytes, as: UTF8.self)
    }

    /// 网页显示不了的（EMF、WMF 这些 Windows 图形）画一个框说明是什么。
    private static func shown(_ data: Data?) -> (Data, String) {
        if let data, let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
           let type = (CGImageSourceGetType(source) as String?).flatMap({ UTType($0) }),
           [UTType.png, .jpeg, .gif, .bmp, .tiff, .webP, .heic, .ico].contains(type), let mime = type.preferredMIMEType,
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
           width > 0, height > 0, width <= 100_000_000 / height { return (data, mime) }
        let label = String(localized: "Picture (preview not available)")
        let svg = "<svg xmlns='http://www.w3.org/2000/svg' width='260' height='90'><rect x='1' y='1' width='258' height='88' fill='#f4f4f6' stroke='#c8c8cc'/>"
            + "<text x='130' y='50' text-anchor='middle' font-family='-apple-system' font-size='13' fill='#6e6e73'>\(label)</text></svg>"
        return (Data(svg.utf8), "image/svg+xml")
    }
}
