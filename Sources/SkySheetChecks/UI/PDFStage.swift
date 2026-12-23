import AppKit
import CoreText
import ImageIO
import PDFKit
import SkyPDF
import SkyPDFEditor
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

/// 不让系统把它挪回屏幕里。
private final class PDFGhostWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// 离屏窗口里的 PDF 编辑器。鼠标和键盘事件直接交给这个窗口，不经过系统。
@MainActor
final class PDFStage {
    let session: PDFEditSession
    let window: NSWindow
    private var time = ProcessInfo.processInfo.systemUptime

    convenience init(_ session: PDFEditSession, size: NSSize = NSSize(width: 1000, height: 760)) {
        self.init(session, controller: NSHostingController(rootView: PDFEditorView(session: session, chooseImage: {}, export: {})), size: size)
    }

    init(_ session: PDFEditSession, controller: NSViewController, size: NSSize = NSSize(width: 1000, height: 760)) {
        self.session = session
        // 不用 OffscreenWindow.make 的 defer：那样的窗口没有编号，事件认不出是给谁的。这个窗口同样从不放上屏幕。
        window = PDFGhostWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(size)
    }

    /// 没排进窗口列表的窗口，系统不把鼠标事件交给里面的手势。要点、要拖的自检先调它：窗口全透明、放在屏幕外很远的地方、
    /// 排在最后面、不收真的鼠标，用户什么也看不见，也不抢焦点。
    func acceptEvents() {
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.stationary, .ignoresCycle, .transient]
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        window.orderBack(nil)
    }

    func leave() { window.orderOut(nil) }

    func settle(_ milliseconds: Int = 350) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
        window.layoutIfNeeded()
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
        let canvas = session.canvas
        let frame = canvas.layout.frame(of: page)
        let shown = CGPoint(x: frame.minX + point.x * canvas.zoom - canvas.visible.minX, y: frame.minY + point.y * canvas.zoom - canvas.visible.minY)
        let area = scroll.convert(scroll.bounds, to: nil)
        return NSPoint(x: area.minX + shown.x, y: area.maxY - shown.y)
    }

    /// 从整窗位图里裁出这一页，按页面坐标取像素。页面要整页看得见。
    func picture(ofPage page: Int) -> Raster? {
        guard let bitmap = OffscreenWindow.render(window), let image = bitmap.cgImage, let content = window.contentView,
              let corner = location(page: page, .zero) else { return nil }
        let pixels = CGFloat(image.width) / content.bounds.width
        let frame = session.canvas.layout.frame(of: page)
        let crop = CGRect(x: corner.x * pixels, y: (content.bounds.height - corner.y) * pixels, width: frame.width * pixels, height: frame.height * pixels)
        return image.cropping(to: crop.integral).flatMap { Raster($0, scale: pixels * session.canvas.zoom) }
    }

    private func send(_ type: NSEvent.EventType, _ location: NSPoint, count: Int = 1) {
        time += 0.02
        guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: time, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: count, pressure: type == .leftMouseUp ? 0 : 1) else { return }
        if ProcessInfo.processInfo.environment["PDF_TRACE"] != nil, type != .leftMouseDragged {
            print("trace \(type.rawValue) at \(location) window \(window.windowNumber) \(event.window === window) hit \(String(describing: window.contentView?.superview?.hitTest(location)))")
        }
        window.sendEvent(event)
    }

    func click(page: Int, at point: CGPoint, count: Int = 1) async {
        guard let place = location(page: page, point) else { return }
        for click in 1...count {
            send(.leftMouseDown, place, count: click)
            await Task.yield()
            send(.leftMouseUp, place, count: click)
            await Task.yield()
        }
        await settle()
    }

    func drag(page: Int, from point: CGPoint, by distance: CGSize) async {
        guard let place = location(page: page, point) else { return }
        let zoom = session.canvas.zoom
        send(.leftMouseDown, place)
        for step in 1...8 {
            let share = CGFloat(step) / 8
            send(.leftMouseDragged, NSPoint(x: place.x + distance.width * zoom * share, y: place.y - distance.height * zoom * share))
            await Task.yield()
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
        time += 0.02
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: time, windowNumber: window.windowNumber,
                                               context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code) else { continue }
            window.sendEvent(event)
        }
    }
}
