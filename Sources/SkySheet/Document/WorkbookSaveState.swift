import Foundation

/// 工作簿保存到哪一步了。底栏显示的字和 MCP 的 get_status 都从这一个值来（`SheetSession.saveState`）：
/// 以前底栏自己存一句话、get_status 另看「有没有改动」，保存以后两边说法对不上（作者报告 BUG-002）。
enum WorkbookSaveState: Equatable {
    /// 打开（或重新载入）以后没改过，和文件里一样。
    case unchanged
    /// 改动已经交给后台，还没确认写进文件。
    case saving
    case saved
    /// 写进去了，可 csv / tsv 只放得下一张表的值：别的表只在本机历史里，文件单独发出去就没有（PR #36 审查第 1 条）。
    case savedOneSheet
    /// 没写进文件，和原因。改动还在窗口里。
    case failed(String)
    /// 这份工作簿还没有自己的文件（从恢复副本打开的），自动保存没有地方写，要用户按 ⌘S 选位置。
    case unsaved

    /// 底栏上的字。刚打开、没改过的不显示。
    var label: String? {
        switch self {
        case .unchanged: nil
        case .saving: String(localized: "Saving…")
        case .saved: String(localized: "Saved")
        case .savedOneSheet: String(localized: "Saved · this file holds only one sheet")
        case .failed(let reason): String(localized: "Couldn't save · \(reason)")
        case .unsaved: String(localized: "Not saved yet · ⌘S to choose a location")
        }
    }

    /// get_status 的 `save_state`。没改过的和存好了的对 AI 是一回事：文件里就是现在这样。
    var code: String {
        switch self {
        case .unchanged, .saved, .savedOneSheet: "saved"
        case .saving: "saving"
        case .failed: "failed"
        case .unsaved: "unsaved"
        }
    }

    /// 没存成的原因，只有 failed 有（get_status 的 `save_error`）。
    var reason: String? {
        if case .failed(let reason) = self { reason } else { nil }
    }

    /// 存了但文件里不全时，告诉 AI 缺什么、怎么办（get_status 的 `save_note`）。
    var note: String? {
        guard self == .savedOneSheet else { return nil }
        return "This .csv or .tsv file holds the values of one sheet only. The other sheets are kept in SkyFolio's "
            + "local history, not in the file. To hand over everything, write an .xlsx with save_copy."
    }

    /// 有没有还没进文件的改动。
    var hasUnsavedChanges: Bool {
        switch self {
        case .unchanged, .saved, .savedOneSheet: false
        case .saving, .failed, .unsaved: true
        }
    }
}
