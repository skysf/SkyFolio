import AppKit
import ObjectiveC

@_silgen_name("swift_demangle")
private func swiftDemangle(_ name: UnsafePointer<CChar>?, _ length: UInt, _ output: UnsafeMutablePointer<CChar>?,
                           _ outputLength: UnsafeMutablePointer<UInt>?, _ flags: UInt32) -> UnsafeMutablePointer<CChar>?

/// 自检的总闸：这个进程里谁想把窗口放上屏幕都放不上去，并记一条失败，写明哪一组、从哪里调的。
/// 作者正在用这台 Mac；`.prohibited` 只管不进 Dock、不抢焦点，挡不住 orderFront（2026-12-24 发现 show 和 open_file 一直在这样做）。
/// sheet、NSAlert、保存面板不走 orderFront，所以连它们的入口和 AppKit 最后汇到的那个私有方法一起挡。
/// 只在自检里换这些方法，正式的 App 里没有。
@MainActor
enum ScreenGate {
    /// 被挡下来的：方法名和调用的地方。
    private(set) static var stopped: [String] = []
    private static var isTesting = false

    /// 在建任何窗口之前装上。
    static func install() {
        let window: AnyClass = NSWindow.self
        block(window, "orderFront:")
        block(window, "makeKeyAndOrderFront:")
        block(window, "orderFrontRegardless")
        blockOrdering(window)
        block(window, "beginSheet:completionHandler:")
        block(window, "beginCriticalSheet:completionHandler:")
        block(NSAlert.self, "beginSheetModalForWindow:completionHandler:")
        block(NSAlert.self, "runModal")
        block(NSSavePanel.self, "beginSheetModalForWindow:completionHandler:")
        block(NSSavePanel.self, "beginWithCompletionHandler:")
        block(NSSavePanel.self, "runModal")
        block(NSApplication.self, "runModalForWindow:")
        // 上面漏掉的（弹出框、AppKit 自己的窗口）最后都到这里。私有的，名字随系统变：没有就靠下面的自测和 onScreen 查。
        block(window, "_reallyDoOrderWindowAboveOrBelow:")
    }

    /// 换成什么都不做。多出来的参数用不着；返回 0，对 runModal 就是没有回答。
    private static func block(_ type: AnyClass, _ name: String) {
        guard let method = class_getInstanceMethod(type, NSSelectorFromString(name)) else { return }
        let body: @convention(block) (AnyObject) -> Int = { _ in
            MainActor.assumeIsolated { stop(name) }
            return 0
        }
        // 只换这个类自己的：父类的方法被换掉会连累别的类。
        class_replaceMethod(type, method_getName(method), imp_implementationWithBlock(body), method_getTypeEncoding(method))
    }

    /// 收起来（orderOut）照常放行，只挡摆出来的。
    private static func blockOrdering(_ type: AnyClass) {
        let selector = #selector(NSWindow.order(_:relativeTo:))
        guard let method = class_getInstanceMethod(type, selector) else { return }
        typealias Order = @convention(c) (AnyObject, Selector, Int, Int) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Order.self)
        let body: @convention(block) (AnyObject, Int, Int) -> Void = { target, place, other in
            if place == NSWindow.OrderingMode.out.rawValue { return original(target, selector, place, other) }
            MainActor.assumeIsolated { stop("orderWindow:relativeTo:") }
        }
        method_setImplementation(method, imp_implementationWithBlock(body))
    }

    private static func stop(_ name: String) {
        stopped.append(name)
        if !isTesting { fail("something tried to put a window on the screen: \(name) from \(callers())") }
    }

    /// 本程序里最近的几层，去掉总闸自己。
    private static func callers() -> String {
        let frames = Thread.callStackSymbols.compactMap { line -> String? in
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count > 3, parts[1] == "SkySheet", let name = demangled(String(parts[3])), !name.contains("ScreenGate") else { return nil }
            return name
        }
        return frames.prefix(3).joined(separator: " < ")
    }

    private static func demangled(_ name: String) -> String? {
        guard let text = name.withCString({ swiftDemangle($0, UInt(strlen($0)), nil, nil, 0) }) else { return name }
        defer { free(text) }
        return String(cString: text)
    }

    /// 窗口服务器说这个进程有几个窗口在屏幕上。不看 isVisible：要问的是用户看不看得见。
    static var onScreen: [String] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == getpid() }.map { "\($0[kCGWindowBounds as String] ?? "?")" }
    }

    /// 临时对照，只在 CI 的机器上：没有总闸时，.prohibited 的进程能不能把窗口真的放上屏幕。问清楚就删。
    static func controlOnCI() {
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] != nil else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        print("control: ordered front without the gate, visible \(window.isVisible), on screen \(onScreen)")
        window.orderOut(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        print("control: after ordering out, on screen \(onScreen)")
        var count: UInt32 = 0
        let list = class_copyMethodList(NSWindow.self, &count)
        let names = UnsafeBufferPointer(start: list, count: Int(count)).map { NSStringFromSelector(method_getName($0)) }
            .filter { $0.contains("rderWindow") || $0.contains("rderFront") }
        print("control: \(names.sorted())")
    }

    /// 总闸自己要先过：每条路都真的走一遍，一个窗口也不许出来。
    static func selfTest() async {
        Checks.currentGroup = "checks never put a window on the screen"
        isTesting = true
        defer { isTesting = false }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        func sheet() -> NSWindow { NSWindow(contentRect: NSRect(x: 0, y: 0, width: 60, height: 40), styleMask: [.titled], backing: .buffered, defer: false) }
        let alert = NSAlert(), save = NSSavePanel(), popover = NSPopover()
        popover.contentViewController = NSViewController()
        popover.contentViewController?.view = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
        let ways: [(String, () -> Void)] = [
            ("orderFront", { window.orderFront(nil) }), ("orderFrontRegardless", { window.orderFrontRegardless() }),
            ("makeKeyAndOrderFront", { window.makeKeyAndOrderFront(nil) }), ("order(.above)", { window.order(.above, relativeTo: 0) }),
            ("a window controller", { NSWindowController(window: window).showWindow(nil) }),
            ("a sheet", { window.beginSheet(sheet()) }), ("a critical sheet", { window.beginCriticalSheet(sheet()) }),
            ("an alert", { alert.beginSheetModal(for: window) }), ("a modal alert", { _ = NSAlert().runModal() }),
            ("a save panel", { save.beginSheetModal(for: window) { _ in } }), ("a modal save panel", { _ = NSSavePanel().runModal() }),
            ("an open panel", { NSOpenPanel().begin { _ in } }), ("a modal open panel", { _ = NSOpenPanel().runModal() })]
        for (name, run) in ways {
            let before = stopped.count
            run()
            check(stopped.count > before, "\(name) is stopped")
        }
        // 弹出框要先有看得见的窗口才肯出来，这里只看它出不出得来。
        popover.show(relativeTo: .zero, of: window.contentView!, preferredEdge: .minY)
        try? await Task.sleep(for: .milliseconds(300))
        checkEqual(onScreen, [], "nothing reached the screen")
        check(!window.isVisible, "and the window knows it")
        popover.close()
        window.close()
    }
}
