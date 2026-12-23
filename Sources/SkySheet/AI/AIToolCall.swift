import Foundation

/// 一次工具调用：什么时候到的，还占不占着队（AIToolRouter 按到达顺序一个接一个做）。
@MainActor
final class AIToolCall {
    /// PDF 的文字最多等到请求到达后这么久，排队的时间也算在里面。常见的客户端 60 秒就不等了
    /// （MCP 官方 SDK 的默认值，Claude 桌面版也有人报到是这个数），早一点回一句「还在读」，比让它超时好。
    /// 读的活不停，再问就有。自检里改短。
    static var textWait: Duration = .seconds(50)

    let arrivedAt: ContinuousClock.Instant
    private(set) var isQueued = true
    private var next: CheckedContinuation<Void, Never>?

    init(arrivedAt: ContinuousClock.Instant) { self.arrivedAt = arrivedAt }

    var textDeadline: ContinuousClock.Instant { arrivedAt + Self.textWait }

    /// 让出队伍，后面的调用接着做。做完时一定会调；要等很久、又不改任何东西的，等之前先调。
    /// 让出以后别的工具可能已经做完了，所以只许再读只读的内容，不许改界面、「当前文档」和已读标记。
    func leaveQueue() {
        isQueued = false
        next?.resume()
        next = nil
    }

    /// 只有排在它后面的那一个会等。
    func waitForTurnToEnd() async {
        guard isQueued else { return }
        await withCheckedContinuation { next = $0 }
    }
}
