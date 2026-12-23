import AppKit
import SkyPDF
@testable import SkyPDFEditor

/// 临时诊断，只打印：macOS 15 上，真画布跳到一页以后马上被挪走，为什么会停在跳转的目标。本机没有 macOS 15，看 CI 日志。
/// 每一组只差一处。画面每动一下，都记是谁动的（调用栈里头几个有名字的函数）。
@MainActor
func pdfCanvasProbe() async {
    print("diag system \(ProcessInfo.processInfo.operatingSystemVersionString)")
    enum Way { case clip, wheel }
    struct Case { let name: String, way: Way, delay: Int?, size: NSSize, keeps: Bool, pages: Int }
    let wide = NSSize(width: 1000, height: 760), narrow = NSSize(width: 650, height: 760)
    let cases = [
        Case(name: "A clip, same turn", way: .clip, delay: nil, size: wide, keeps: false, pages: 600),
        Case(name: "B clip, after the canvas is at rest", way: .clip, delay: 0, size: wide, keeps: false, pages: 600),
        Case(name: "C clip, 300 ms after rest", way: .clip, delay: 300, size: wide, keeps: false, pages: 600),
        Case(name: "D wheel, same turn", way: .wheel, delay: nil, size: wide, keeps: false, pages: 600),
        Case(name: "E clip, same turn, no thumbnails", way: .clip, delay: nil, size: narrow, keeps: false, pages: 600),
        Case(name: "F clip, same turn, target kept", way: .clip, delay: nil, size: wide, keeps: true, pages: 600),
    ]
    for probe in cases {
        do {
            let session = try PDFEditSession(bytes: try PDFSamples.plain(pages: probe.pages), undoManager: nil)
            let stage = PDFStage(session, size: probe.size)
            PDFCanvasModel.keepsTarget = probe.keeps
            defer {
                PDFCanvasModel.trace = nil
                PDFCanvasModel.keepsTarget = false
            }
            await stage.settle()
            // 和自检里一样，先跳过几次。
            for page in [299, 599] { session.page = page; await stage.settle() }
            guard let scroll = stage.canvasScrollView, let canvas = stage.canvas else { print("diag \(probe.name): no canvas"); continue }
            for (jump, away) in [(300, 500), (10, 200)] {
                print("diag == \(probe.name): \(jump) -> \(away), document \(Int(scroll.documentView?.frame.height ?? 0)), thumbnails \(canvas.visible.width < probe.size.width - 100)")
                let start = ContinuousClock.now
                var lines = 0
                func log(_ text: String) {
                    lines += 1
                    guard lines <= 60 else { return }
                    let passed = start.duration(to: .now)
                    print("diag   \(Int(Double(passed.components.attoseconds) / 1e15) + Int(passed.components.seconds) * 1000) ms \(text)")
                }
                PDFCanvasModel.trace = log
                let watcher = ScrollWatcher(scroll, log: log)
                session.page = jump
                let arrived = await stage.wait { stage.rests(at: jump) }
                if let delay = probe.delay {
                    await stage.wait { canvas.isAtRest }
                    if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                }
                log("user leaves, arrived \(arrived), at rest \(canvas.isAtRest), target \(canvas.request != nil)")
                let distance = canvas.layout.frame(of: away).minY - canvas.layout.frame(of: jump).minY
                switch probe.way {
                case .clip: stage.userScrolls(to: away)
                case .wheel: stage.wheel(by: Int32(distance))
                }
                log("user left, now \(Int(scroll.contentView.bounds.minY))")
                await stage.settle(600)
                log("end")
                watcher.stop()
                PDFCanvasModel.trace = nil
                print("diag result \(probe.name): \(jump) -> \(away) \(stage.rests(at: away) ? "stayed" : "LOST"), \(stage.scrollState)")
            }
        } catch { print("diag \(probe.name): \(error)") }
    }
}

/// 滚动视图每挪一下、内容每变一次高都记下来。
@MainActor
private final class ScrollWatcher: NSObject {
    private let scroll: NSScrollView
    private let log: (String) -> Void
    private var last: CGFloat

    init(_ scroll: NSScrollView, log: @escaping (String) -> Void) {
        self.scroll = scroll
        self.log = log
        last = scroll.contentView.bounds.minY
        super.init()
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.documentView?.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(resized), name: NSView.frameDidChangeNotification, object: scroll.documentView)
    }

    func stop() { NotificationCenter.default.removeObserver(self) }

    @objc private func moved() {
        let now = scroll.contentView.bounds.minY
        guard now != last else { return }
        log("moved \(Int(last)) -> \(Int(now)) by \(callers())")
        last = now
    }

    @objc private func resized() { log("document height \(Int(scroll.documentView?.frame.height ?? 0)) by \(callers())") }
}

/// 谁在挪：跳过通知中心和本函数，取接下来的几个函数名。
private func callers() -> String {
    Thread.callStackSymbols.dropFirst(3)
        .compactMap { line -> String? in
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count > 3 else { return nil }
            let name = String(parts[3...].joined(separator: " ").prefix(110))
            return ["CFNOTIFICATION", "_CFXNotification", "_CFXRegistration", "NSNotificationCenter", "closure #", "$sypSg", "Notification"].contains { name.contains($0) }
                ? nil : "\(parts[1]):\(name)"
        }
        .prefix(9).joined(separator: " < ")
}
