import AppKit
import CoreText
import ImageIO
import PDFKit
import SkyPDF
@testable import SkyPDFEditor
import SwiftUI
import UniformTypeIdentifiers

/// 现造的 PDF 和图片，全是编的内容。
enum PDFSamples {
    static func plain(pages: Int, size: CGSize = CGSize(width: 595, height: 842)) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: size)
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        for page in 1...pages {
            context.beginPDFPage(nil)
            let font = CTFontCreateWithName("Helvetica" as CFString, 16, nil)
            for line in 0..<12 {
                let text = NSAttributedString(string: "Harbor page \(page), line \(line + 1): tide tables and berths", attributes: [.font: font])
                context.textPosition = CGPoint(x: 60, y: size.height - 80 - CGFloat(line) * 26)
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    /// 四页：不转、转 90、转 180 又裁过、转 270，纸张大小也不一样。
    static func turned() throws -> Data {
        let result = PDFDocument()
        for (index, (size, rotation)) in [(CGSize(width: 595, height: 842), 0), (CGSize(width: 842, height: 595), 90),
                                          (CGSize(width: 640, height: 900), 180), (CGSize(width: 700, height: 560), 270)].enumerated() {
            guard let page = PDFDocument(data: try plain(pages: 1, size: size))?.page(at: 0) else { throw CocoaError(.fileReadUnknown) }
            page.rotation = rotation
            if index == 2 { page.setBounds(CGRect(x: 35, y: 50, width: 560, height: 800), for: .cropBox) }
            result.insert(page, at: index)
        }
        guard let data = result.dataRepresentation() else { throw CocoaError(.fileWriteUnknown) }
        return data
    }

    /// 要密码才能打开的。
    static func locked() throws -> Data {
        guard let document = PDFDocument(data: try plain(pages: 1)),
              let data = document.dataRepresentation(options: [PDFDocumentWriteOption.userPasswordOption: "pier", .ownerPasswordOption: "owner"])
        else { throw CocoaError(.fileWriteUnknown) }
        return data
    }

    /// 四个角颜色不同，摆反了一眼看得出。
    static func image(width: Int, height: Int, orientation: Int = 1) throws -> Data {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CocoaError(.fileWriteUnknown) }
        let half = CGSize(width: width / 2, height: height / 2)
        for (index, color) in [CGColor(srgbRed: 0.9, green: 0.1, blue: 0.1, alpha: 1), CGColor(srgbRed: 0.1, green: 0.7, blue: 0.2, alpha: 1),
                               CGColor(srgbRed: 0.1, green: 0.2, blue: 0.9, alpha: 1), CGColor(srgbRed: 0.95, green: 0.8, blue: 0.1, alpha: 1)].enumerated() {
            context.setFillColor(color)
            context.fill(CGRect(origin: CGPoint(x: CGFloat(index % 2) * half.width, y: CGFloat(index / 2) * half.height), size: half))
        }
        let data = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }
}

/// 离屏窗口里的 PDF 编辑器。鼠标和键盘事件直接交给这个窗口，不经过系统。
@MainActor
final class PDFStage {
    let session: PDFEditSession
    let window: NSWindow
    private weak var pressed: NSView?
    /// 这个窗口里那个视图的滚动和缩放。第一次 settle 时认下来：视图刚出现，最近用过的就是它。
    /// 一个会话开几个窗口时，建一个、settle 一个。
    private(set) var canvas: PDFCanvasModel!
    private var hasCanvas = true

    convenience init(_ session: PDFEditSession, size: NSSize = NSSize(width: 1000, height: 760)) {
        self.init(session, controller: NSHostingController(rootView: PDFEditorView(session: session, chooseImage: {}, export: {})), size: size)
    }

    /// 导出选项那一页，没有画布。
    convenience init(_ session: PDFEditSession, options: PDFExportOptionsView) {
        self.init(session, controller: NSHostingController(rootView: options), size: NSSize(width: 420, height: 520))
        hasCanvas = false
    }

    private init(_ session: PDFEditSession, controller: NSViewController, size: NSSize) {
        self.session = session
        // 不用 OffscreenWindow.make 的 defer：那样的窗口没有编号，事件认不出是给谁的。这个窗口同样从不放上屏幕。
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(size)
    }

    /// 文档自己的窗口。
    init(_ session: PDFEditSession, window: NSWindow) {
        self.session = session
        self.window = window
    }

    func settle(_ milliseconds: Int = 350) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
        window.layoutIfNeeded()
        guard hasCanvas else { return }
        await wait { session.canvas != nil }
        if canvas == nil { canvas = session.canvas }
        // 忙的机器上光等固定的时间不够，再等画布自己说停稳了。
        await wait { canvas?.isAtRest == true }
    }

    /// 再等页面画清楚：忙的时候先看到的是垫在下面的小图。
    func settleDrawn() async {
        await settle()
        await session.waitUntilDrawn()
        // 图片画好以后，界面还要一轮才换上去。
        await settle(200)
    }

    /// 等条件成立，最多等 limit。机器忙的时候慢一点也不算错，真不成立才算。
    @discardableResult
    func wait(_ limit: Duration = .seconds(8), until ready: () -> Bool) async -> Bool {
        let end = ContinuousClock.now + limit
        while !ready() {
            guard ContinuousClock.now < end else { return false }
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    /// 出错时打印：滚动容器真在哪里，画布以为在哪里，还有没有没到的目标。
    var scrollState: String {
        "scroll view at \(canvasScrollView?.documentVisibleRect.minY ?? -1), canvas at \(canvas.visible.minY), page \(canvas.page), "
            + "target \(canvas.request.map { "\($0.point.y) #\($0.id)" } ?? "none"), content \(canvas.layout.contentSize.height)"
    }

    /// 用户用滚轮把画布滚到这一页开头。
    /// 不直接挪滚动视图：macOS 15 的 SwiftUI 把一次跳转摆两遍，第二遍晚几十毫秒，中间直接挪的会被盖掉；
    /// 真的滚轮事件不会（2026-12-24 在 macOS 15.8 上逐次记录过）。
    /// 机器忙时 AppKit 收下滚轮事件，过一秒多才真的滚；不等它，下一次滚动会和这一次加在一起。返回它动了没有。
    func userScrolls(to page: Int) async -> Bool {
        guard let scroll = canvasScrollView else { return false }
        let from = scroll.documentVisibleRect.minY
        wheel(by: Int32((canvas.layout.frame(of: page).minY - 4 - from).rounded()))
        return await wait { abs(scroll.documentVisibleRect.minY - from) > 1 }
    }

    /// 鼠标滚轮往下滚这么多点。事件在本进程里造好，直接交给这个滚动视图，不发给系统。
    func wheel(by distance: Int32) {
        guard let source = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -distance, wheel2: 0, wheel3: 0),
              let event = NSEvent(cgEvent: source) else { return }
        canvasScrollView?.scrollWheel(with: event)
    }

    /// 滚动容器真的停在这一页开头附近。
    func rests(at page: Int) -> Bool {
        guard let scroll = canvasScrollView else { return false }
        return abs(scroll.documentVisibleRect.minY - min(canvas.layout.frame(of: page).minY, canvas.layout.contentSize.height - canvas.visible.height)) < 20
    }

    /// 什么都不做的时候主线程占多少（0 到 1）。界面自己绕圈重画会一直占满。
    func idleLoad() async -> Double {
        func used() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        }
        let before = used()
        try? await Task.sleep(for: .milliseconds(400))
        return (used() - before) / 0.4
    }

    var canvasScrollView: NSScrollView? {
        var queue: [NSView] = window.contentView.map { [$0] } ?? []
        var found: [NSScrollView] = []
        while !queue.isEmpty {
            let next = queue.removeFirst()
            if let scroll = next as? NSScrollView { found.append(scroll) }
            queue += next.subviews
        }
        return found.max { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) }
    }

    /// 页面坐标（左上角原点）换成窗口坐标（左下角原点）。
    private func location(page: Int, _ point: CGPoint) -> NSPoint? {
        guard let scroll = canvasScrollView else { return nil }
        let frame = canvas.layout.frame(of: page)
        let shown = CGPoint(x: frame.minX + point.x * canvas.zoom - canvas.visible.minX, y: frame.minY + point.y * canvas.zoom - canvas.visible.minY)
        let area = scroll.convert(scroll.bounds, to: nil)
        return NSPoint(x: area.minX + shown.x, y: area.maxY - shown.y)
    }

    /// SwiftUI 的辅助功能节点不声明 NSAccessibilityProtocol，只是有同名的方法，所以按名字取。
    private func accessibility(_ item: Any, _ name: String) -> Any? {
        guard let object = item as? NSObject, object.responds(to: Selector((name))) else { return nil }
        return object.value(forKey: name)
    }

    private func identifier(_ item: Any) -> String? { accessibility(item, "accessibilityIdentifier") as? String }

    /// 辅助功能树里带这个标识的元素占的地方（屏幕坐标）。
    private func place(of wanted: String) -> NSRect? { node(wanted).flatMap { (accessibility($0, "accessibilityFrame") as? NSValue)?.rectValue } }

    func shows(_ wanted: String) -> Bool { node(wanted) != nil }
    func isEnabled(_ wanted: String) -> Bool { node(wanted).flatMap { accessibility($0, "isAccessibilityEnabled") as? Bool } ?? false }
    /// 读屏软件会念出来的字。
    func words(of wanted: String) -> String {
        node(wanted).map { node in ["accessibilityLabel", "accessibilityValue"].compactMap { accessibility(node, $0) as? String }.joined(separator: " ") } ?? ""
    }

    private func node(_ wanted: String) -> Any? {
        // 没有辅助功能客户端时，SwiftUI 不建这棵树。告诉它有人在看。
        NSApp.perform(Selector(("accessibilitySetValue:forAttribute:")), with: NSNumber(value: true), with: "AXEnhancedUserInterface")
        var queue: [Any] = window.contentView.map { [$0] } ?? []
        while !queue.isEmpty {
            let next = queue.removeFirst()
            if identifier(next) == wanted { return next }
            queue += accessibility(next, "accessibilityChildren") as? [Any] ?? []
        }
        return nil
    }

    /// 在这个元素正中摸到的是不是它自己（或它里面的东西）。问的是装 SwiftUI 的那个视图：从窗口问起，
    /// AppKit 遇到滚动视图就停在它那里，任何 SwiftUI 的滚动列表都这样，看不出有没有被别的东西挡住。
    func isReachable(_ wanted: String) -> Bool {
        guard let frame = place(of: wanted) else { return false }
        var found: Any? = window.contentView?.accessibilityHitTest(NSPoint(x: frame.midX, y: frame.midY))
        for _ in 0..<20 {
            guard let current = found else { return false }
            if identifier(current) == wanted { return true }
            found = accessibility(current, "accessibilityParent")
        }
        return false
    }

    /// 按下一个按钮，和读屏软件按它一样，按不动的按了没反应。系统样式的按钮不能用 click：
    /// 它按下后自己等鼠标松开，而松开的事件没有进系统的队列，会一直等下去。
    func press(button identifier: String) async {
        if let button = node(identifier) as? NSObject, button.responds(to: Selector(("accessibilityPerformPress"))) {
            button.perform(Selector(("accessibilityPerformPress")))
        }
        await settle()
    }

    /// 在元素正中点一下。
    func click(on identifier: String) async {
        guard let frame = place(of: identifier) else { return }
        let point = window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        send(.leftMouseDown, point)
        send(.leftMouseUp, point)
        await settle()
    }

    /// 从整窗位图里裁出这一页，按页面坐标取像素。页面要整页看得见。
    func picture(ofPage page: Int) -> Raster? {
        guard let bitmap = OffscreenWindow.render(window), let image = bitmap.cgImage, let content = window.contentView,
              let corner = location(page: page, .zero) else { return nil }
        let pixels = CGFloat(image.width) / content.bounds.width
        let frame = canvas.layout.frame(of: page)
        let crop = CGRect(x: corner.x * pixels, y: (content.bounds.height - corner.y) * pixels, width: frame.width * pixels, height: frame.height * pixels)
        return image.cropping(to: crop.integral).flatMap { Raster($0, scale: pixels * canvas.zoom) }
    }

    private func send(_ type: NSEvent.EventType, _ location: NSPoint, count: Int = 1, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: time, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: count, pressure: type == .leftMouseUp ? 0 : 1) else { return }
        // 直接交给点中的视图：从不上屏的窗口，系统不替它分发鼠标事件，SwiftUI 的手势只从视图这一层收。
        guard let hit = window.contentView?.superview?.hitTest(location) else { return }
        switch type {
        case .leftMouseDown: pressed = hit; hit.mouseDown(with: event)
        case .leftMouseUp: (pressed ?? hit).mouseUp(with: event)
        default: (pressed ?? hit).mouseDragged(with: event)
        }
    }

    func click(page: Int, at point: CGPoint, count: Int = 1) async {
        guard let place = location(page: page, point) else { return }
        // 两下之间不等：忙的机器上一等就过了双击的时限。事件自己带着真人点击的间隔。
        let start = ProcessInfo.processInfo.systemUptime
        for click in 1...count {
            let time = start + Double(click - 1) * 0.12
            send(.leftMouseDown, place, count: click, at: time)
            send(.leftMouseUp, place, count: click, at: time + 0.04)
        }
        await settle()
    }

    func drag(page: Int, from point: CGPoint, by distance: CGSize) async {
        guard let place = location(page: page, point) else { return }
        let zoom = canvas.zoom
        send(.leftMouseDown, place)
        for step in 1...8 {
            let share = CGFloat(step) / 8
            send(.leftMouseDragged, NSPoint(x: place.x + distance.width * zoom * share, y: place.y - distance.height * zoom * share))
            // 每挪一下都让界面跟上一次：真人拖动也是一帧一帧的。
            try? await Task.sleep(for: .milliseconds(10))
        }
        send(.leftMouseUp, NSPoint(x: place.x + distance.width * zoom, y: place.y - distance.height * zoom))
        await settle()
    }

    enum Key { case delete, escape
        var code: UInt16 { self == .delete ? 51 : 53 }
        var text: String { self == .delete ? "\u{7f}" : "\u{1b}" }
    }

    func press(_ key: Key) { send(key: key.text, code: key.code) }
    func type(_ text: String) { for letter in text { send(key: String(letter), code: 0) } }

    private func send(key: String, code: UInt16) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code) else { continue }
            window.sendEvent(event)
        }
    }
}
