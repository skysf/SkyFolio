import Foundation

/// 读一份 PDF 总共肯花多少力气，整次共用一份。各处各设各的上限挡不住坏文件：几十 KB 就能写出几百段 xref、几千个对象流，
/// 每一处都不超，加起来没完没了。
///
/// 用完了，或者用户点了取消，从此什么都读不出来，调用方当成「读不通」处理；是取消的话，它接着遇到 Task.checkCancellation 就停下。
final class PDFReadBudget {
    /// 按读过、解开的字节算。正常文件只用得到零头：1,988 份系统自带的 PDF，把每个对象都读一遍，最多的一份用了 0.6 MB（2026-12-24 实测）。
    static let limit = 512 * 1024 * 1024

    private(set) var left: Int
    private var sinceLastLook = 0
    var isSpent: Bool { left <= 0 }

    init(_ limit: Int = limit) { left = limit }

    /// 每做一小段就来报一次，不要攒到最后：取消要靠它才停得下来。返回 false 就别再往下做。
    func spend(_ bytes: Int) -> Bool {
        left -= min(left, bytes)
        sinceLastLook += bytes
        if sinceLastLook >= 1 << 18 {
            sinceLastLook = 0
            if Task.isCancelled { left = 0 }
        }
        return left > 0
    }
}
