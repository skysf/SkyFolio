import AppKit
import Observation
import SwiftUI

/// 只打印、不判断：同一套滚动写法在不同系统上各是什么反应。本机没有 macOS 15，靠 CI 的日志看。
/// 每一行是一种组合：目标到了以后松不松手 × 用什么办法滚走。滚走以后再逼界面更新一次，看会不会被拉回去。
@MainActor
func pdfScrollProbe() async {
    print("diag system \(ProcessInfo.processInfo.operatingSystemVersionString)")
    for release in [false, true] {
        for way in ["clip view", "legacy wheel", "trackpad wheel", "page down"] {
            let model = ProbeModel()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: ProbeView(model: model))
            window.setContentSize(NSSize(width: 400, height: 500))
            func rest() async {
                try? await Task.sleep(for: .milliseconds(250))
                window.layoutIfNeeded()
            }
            await rest()
            guard let scroll = firstScrollView(window.contentView) else { print("diag no scroll view"); continue }
            func at() -> Int { Int(scroll.documentVisibleRect.minY.rounded()) }
            model.target = 3_000
            await rest()
            let arrived = at()
            if release { model.released = true; await rest() }
            let kept = at()
            model.log = []
            switch way {
            case "clip view":
                scroll.contentView.scroll(to: NSPoint(x: 0, y: 6_000))
                scroll.reflectScrolledClipView(scroll.contentView)
            case "page down": scroll.pageDown(nil)
            default:
                // 只在本进程里造一个滚轮事件交给这个滚动视图，不发给系统。
                let phases: [Int64?] = way == "legacy wheel" ? [nil] : [1, 2, 2, 4]
                for phase in phases {
                    guard let source = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -400, wheel2: 0, wheel3: 0) else { continue }
                    if let phase {
                        source.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                        source.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                    }
                    if let event = NSEvent(cgEvent: source) { scroll.scrollWheel(with: event) }
                    try? await Task.sleep(for: .milliseconds(15))
                }
            }
            let moved = at()
            await rest()
            let rested = at()
            model.tick += 1
            await rest()
            let updated = at()
            model.height += 400
            await rest()
            let grown = at()
            print("diag \(release ? "released" : "kept target"), \(way): arrived \(arrived), \(release ? "after release \(kept), " : "")moved to \(moved), rested \(rested), after update \(updated), after growth \(grown) | \(model.log.joined(separator: "; "))")
            window.contentViewController = nil
            window.close()
        }
    }
}

@MainActor
private func firstScrollView(_ view: NSView?) -> NSScrollView? {
    var queue = view.map { [$0] } ?? []
    while !queue.isEmpty {
        let next = queue.removeFirst()
        if let scroll = next as? NSScrollView { return scroll }
        queue += next.subviews
    }
    return nil
}

@MainActor
@Observable
private final class ProbeModel {
    var target: CGFloat?
    var released = false
    var tick = 0
    var height: CGFloat = 12_000
    @ObservationIgnored var log: [String] = []
}

private struct ProbeView: View {
    let model: ProbeModel
    @State private var position = ScrollPosition(edge: .top)

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            ZStack(alignment: .topLeading) {
                Color.clear.frame(width: 400, height: model.height)
                Text("update \(model.tick)").offset(y: 3_100)
            }
        }
        .scrollPosition($position)
        .onChange(of: model.target) { _, target in if let target { position.scrollTo(point: CGPoint(x: 0, y: target)) } }
        .onChange(of: model.released) { position = ScrollPosition() }
        .onChange(of: position) { _, position in
            model.log.append("position \(position.point.map { "\(Int($0.y))" } ?? "none")\(position.isPositionedByUser ? " by user" : "")")
        }
        .onScrollPhaseChange { _, phase in model.log.append("phase \(phase)") }
        .onScrollGeometryChange(for: Int.self) { Int($0.contentOffset.y) } action: { _, y in model.log.append("offset \(y)") }
    }
}
