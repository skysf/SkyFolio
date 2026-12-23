import Darwin
import Foundation
import SkyPDF

/// 导出的最后一步：把文件放到用户选的位置。别的程序可能在任何两步之间动那里的文件，任何一步也可能失败。
/// 不挑几个想得到的时机，而是每一个时机都试一遍，然后清点磁盘：别人的文件一份都不许少，没放回原处的要告诉用户在哪。
@MainActor
func pdfExportTargetChecks() throws {
    Checks.currentGroup = "pdf: saving the export never loses another file"
    let root = try makeTemporaryDirectory()
    var tally = Tally()
    let began = ContinuousClock.now
    for disk in SimulatedDisk.allCases { try tryEverything(on: disk.disk, named: "\(disk)", .everything, in: root, &tally) }
    check(tally.problems.isEmpty, "\(tally.problems.count) of \(tally.runs) runs went wrong:\n" + tally.sample)
    check(tally.runs > 1500, "every moment was tried (\(tally.runs) runs)")
    print("pdf export target: \(tally.runs) runs, up to \(tally.longest) steps, \(tally.kept) with a file set aside, in \(began.duration(to: .now))")

    try pdfKeptFileChecks(root)
    try pdfRealDiskChecks(root)
}

/// 换不回去的时候，文件放在看得见的地方，错误里说得出是哪里。
@MainActor
private func pdfKeptFileChecks(_ root: URL) throws {
    // 用户同意替换的那份，在最后一刻被别人存过；换回去时，那里又被挪空了。
    var scene = try Scene(in: root, replacing: true)
    var error = scene.export(PDFExportDisk(swaps: true, excludes: true), meddling: [.init(.replaces, 2), .init(.movesAway, 3)])
    checkEqual(try? Data(contentsOf: scene.target), scene.strangers[0], "the other app's file goes back to its own place")
    check(error?.localizedDescription.contains("Report.pdf") == true, "and the user is told: \(String(describing: error?.localizedDescription))")

    // 怎么都换不回去。
    scene = try Scene(in: root, replacing: true)
    error = scene.export(PDFExportDisk(swaps: true, excludes: true), meddling: [.init(.replaces, 2)], failing: { $0 == 3 || $0 == 4 ? EIO : 0 })
    let folder = scene.folder.appendingPathComponent("Report (Kept)"), kept = folder.appendingPathComponent("Report.pdf")
    checkEqual(try? Data(contentsOf: kept), scene.strangers[0], "a file that cannot go back is kept in a folder the user can see")
    check(error?.localizedDescription.contains(kept.path) == true, "the message says where: \(String(describing: error?.localizedDescription))")
    // 窗口里的提示：不说「什么都没导出」，那里可能已经是新的那份；按钮能带用户过去。
    if let error { checkEqual(PDFExportFailure(error).kept, [kept], "the notice knows where the file is") }
    checkEqual(PDFExportFailure(PDFExportTargetError.changed("Report.pdf")).kept, [], "nothing to point to when everything went back")

    // 那个文件夹名字已经有了，也不能动里面的东西。
    scene = try Scene(in: root, replacing: true)
    let taken = scene.folder.appendingPathComponent("Report (Kept)")
    try FileManager.default.createDirectory(at: taken, withIntermediateDirectories: false)
    try Data("kept last time".utf8).write(to: taken.appendingPathComponent("Report.pdf"))
    error = scene.export(PDFExportDisk(swaps: true, excludes: true), meddling: [.init(.replaces, 2)], failing: { $0 == 3 || $0 == 4 ? EIO : 0 })
    checkEqual(try? Data(contentsOf: taken.appendingPathComponent("Report.pdf")), Data("kept last time".utf8), "an earlier kept file stays")
    checkEqual(try? Data(contentsOf: scene.folder.appendingPathComponent("Report (Kept) 2/Report.pdf")), scene.strangers[0])

    // 写到一半没地方了：没写完的不留在那里。
    for replacing in [true, false] {
        scene = try Scene(in: root, replacing: replacing)
        let writes = replacing ? 5 : 1
        error = scene.export(PDFExportDisk(swaps: false, excludes: false), failing: { $0 == writes ? ENOSPC : 0 })
        check(error != nil && !scene.contents().contains { $0.data.count < 10 || $0.data == Scene.exported }, "no half-written file is left (\(scene.contents().map(\.path)))")
        check(!replacing || scene.contents().contains { $0.data == Scene.old }, "and the file that was to be replaced is still there")
    }
}

/// 真的磁盘，不假装：映像挂在临时目录里，访达看不到。FAT 会把对换当成普通改名还说成功，只有真的才试得出来。
@MainActor
private func pdfRealDiskChecks(_ root: URL) throws {
    for format in ["ExFAT", "MS-DOS FAT32", "HFS+"] {
        let image = root.appendingPathComponent("\(UUID().uuidString).dmg"), mount = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
        guard runTool("/usr/bin/hdiutil", ["create", "-size", "40m", "-fs", format, "-volname", "CHECK", image.path]) == 0,
              runTool("/usr/bin/hdiutil", ["attach", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image.path]) == 0 else {
            // 机器忙时 hdiutil 偶尔起不来，那不是导出的错；写出来，别当成测过了。
            print("pdf export target: \(format) was NOT checked, hdiutil could not make the disk")
            continue
        }
        defer { _ = runTool("/usr/bin/hdiutil", ["detach", "-force", mount.path]) }
        var tally = Tally()
        let began = ContinuousClock.now
        try tryEverything(on: PDFExportDisk(), named: format, .basics, in: mount, &tally)
        check(tally.problems.isEmpty, "\(format): \(tally.problems.count) of \(tally.runs) runs went wrong:\n" + tally.sample)
        print("pdf export target: a real \(format) disk, \(tally.runs) runs in \(began.duration(to: .now))")
    }
}

private struct Tally {
    var runs = 0, longest = 0, kept = 0
    var problems: [String] = []
    var sample: String { problems.prefix(6).joined(separator: "\n") }
}

private enum SimulatedDisk: CaseIterable {
    case swapsAndExcludes, onlyExcludes, neither
    var disk: PDFExportDisk { PDFExportDisk(swaps: self == .swapsAndExcludes, excludes: self != .neither) }
}

/// 别的程序在第几步之前动了目标位置。
private struct Meddling: CustomStringConvertible {
    enum Way: CaseIterable { case replaces, rewrites, movesAway, originalMovesIn }
    let way: Way, step: Int
    init(_ way: Way, _ step: Int) { (self.way, self.step) = (way, step) }
    var description: String { "\(way) before step \(step)" }
}

/// 试到多细。真的 U 盘格式慢（每千次几十秒）：有一个程序插手的每个时机都试，步骤失败的只在没人插手时试；
/// 两个程序先后插手、插手又失败的，由假装的磁盘来试。
private enum Depth { case everything, basics }

@MainActor
private func tryEverything(on disk: PDFExportDisk, named name: String, _ depth: Depth, in root: URL, _ tally: inout Tally) throws {
    /// 跑一次，清点，返回一共走了几步。
    func run(_ replacing: Bool, _ meddling: [Meddling], _ failure: String = "", _ failing: @escaping @Sendable (Int) -> Int32 = { _ in 0 }) throws -> Int {
        let scene = try Scene(in: root, replacing: replacing)
        let error = scene.export(disk, meddling: meddling, failing: failing)
        tally.runs += 1
        tally.longest = max(tally.longest, scene.steps)
        if scene.contents().contains(where: { $0.path.contains("(Kept)") }) { tally.kept += 1 }
        tally.problems += scene.wrongs(after: error, mayLeaveOwnFiles: !failure.isEmpty)
            .map { "\(name), \(replacing ? "replacing" : "new file"), \(meddling), \(failure): \($0)" }
        try FileManager.default.removeItem(at: scene.folder)
        return scene.steps
    }
    /// 每一步失败一次，或者从那一步起全都失败（盘被拔了），或者那一步说「不支持」。
    func fail(_ replacing: Bool, _ meddling: [Meddling], steps: Int) throws {
        guard meddling.isEmpty || depth == .everything else { return }
        for at in 0..<steps + 2 {
            _ = try run(replacing, meddling, "step \(at) fails") { $0 == at ? EIO : 0 }
            _ = try run(replacing, meddling, "steps from \(at) fail") { $0 >= at ? EIO : 0 }
            _ = try run(replacing, meddling, "step \(at) unsupported") { $0 == at ? ENOTSUP : 0 }
        }
    }
    for replacing in [true, false] {
        let steps = try run(replacing, [])
        try fail(replacing, [], steps: steps)
        for way in Meddling.Way.allCases {
            var step = 0, last = steps
            while step < last {
                let first = Meddling(way, step)
                last = max(last, try run(replacing, [first]))
                try fail(replacing, [first], steps: last)
                // 又来一个。
                for next in Meddling.Way.allCases where depth == .everything {
                    for later in step + 1..<last + 1 { _ = try run(replacing, [first, Meddling(next, later)]) }
                }
                step += 1
            }
        }
    }
}

/// 一次导出的场地：原 PDF、用户同意替换的旧文件（有的话），还有中途插进来的别的程序。
private final class Scene: @unchecked Sendable {
    // 长短各不相同：FAT 的修改时间只准到两秒，靠大小分得开。
    static let old = Data("the earlier export".utf8)
    static let exported = Data("the new export, which is what SkyFolio itself wrote".utf8)
    static let original = Data("the original PDF, open in the editor".utf8)

    let folder: URL, target: URL
    private let source: URL, replacing: Bool
    private(set) var steps = 0
    /// 别的程序存进来的，和它们自己弄没的。
    private(set) var strangers: [Data] = []
    private var gone: [Data] = []
    private var meddling: [Meddling] = []

    init(in root: URL, replacing: Bool) throws {
        folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        target = folder.appendingPathComponent("Report.pdf")
        source = folder.appendingPathComponent("Source.pdf")
        self.replacing = replacing
        try Self.original.write(to: source)
        if replacing { try Self.old.write(to: target) }
    }

    func export(_ disk: PDFExportDisk, meddling: [Meddling] = [], failing: @escaping @Sendable (Int) -> Int32 = { _ in 0 }) -> (any Error)? {
        self.meddling = meddling
        var disk = disk
        disk.before = { [self] _ in
            let step = steps
            steps += 1
            for one in self.meddling where one.step == step { meddle(one.way) }
            return failing(step)
        }
        do {
            try PDFExportTarget(target, disk: disk).write(Self.exported, source: source, bytes: Self.original, stamp: PDFFileStamp(source))
            return nil
        } catch { return error }
    }

    private func meddle(_ way: Meddling.Way) {
        let files = FileManager.default
        let there = try? Data(contentsOf: target)
        let mine = Data(("someone else's work" + String(repeating: "!", count: strangers.count + 1)).utf8)
        switch way {
        case .replaces:
            // 存成新文件再换上去，大多数程序这样存。
            if let there { gone.append(there) }
            try? files.removeItem(at: target)
            if (try? mine.write(to: target)) != nil { strangers.append(mine) }
        case .rewrites:
            // 在原来的文件里直接改写，还是同一个文件。
            if let there { gone.append(there) }
            if (try? mine.write(to: target)) != nil { strangers.append(mine) }
        case .movesAway:
            if there != nil { try? files.moveItem(at: target, to: folder.appendingPathComponent("Elsewhere \(steps).pdf")) }
        case .originalMovesIn:
            guard files.fileExists(atPath: source.path) else { return }
            if let there { gone.append(there) }
            try? files.removeItem(at: target)
            try? files.moveItem(at: source, to: target)
        }
    }

    /// 文件夹里的每一个文件，隐藏的也算。
    func contents() -> [(path: String, data: Data)] {
        let files = FileManager.default
        return ((try? files.subpathsOfDirectory(atPath: folder.path)) ?? []).sorted().compactMap { path in
            var isFolder: ObjCBool = false
            let url = folder.appendingPathComponent(path)
            guard files.fileExists(atPath: url.path, isDirectory: &isFolder), !isFolder.boolValue, let data = try? Data(contentsOf: url) else { return nil }
            return (path, data)
        }
    }

    /// 清点：少了什么、多了什么、有什么没告诉用户。
    func wrongs(after error: (any Error)?, mayLeaveOwnFiles: Bool) -> [String] {
        let found = contents(), told = error?.localizedDescription ?? ""
        func has(_ data: Data) -> Bool { gone.contains(data) || found.contains { $0.data == data } }
        var wrongs: [String] = []
        for stranger in strangers where !has(stranger) { wrongs.append("LOST another app's file") }
        if !has(Self.original) { wrongs.append("LOST the original PDF") }
        if replacing, error != nil, !has(Self.old) { wrongs.append("LOST the file that was to be replaced, although the export failed") }
        if error == nil, !has(Self.exported) { wrongs.append("said it was saved, but it is not there") }
        if error != nil, told.isEmpty { wrongs.append("failed without a reason") }
        for (path, data) in found where path != "Report.pdf" && path != "Source.pdf" && !path.hasPrefix("Elsewhere") {
            // 空的是刚建好、还没写的那份；连删都失败时才留得下来。
            if data == Self.exported || data.isEmpty {
                if !mayLeaveOwnFiles { wrongs.append("left its own file behind: \(path)") }
            } else if !told.contains(path), !(data == Self.old && error == nil && mayLeaveOwnFiles) {
                wrongs.append("did not say where a file went: \(path), said: \(told)")
            }
        }
        if meddling.isEmpty, !mayLeaveOwnFiles, found.map(\.path) != ["Report.pdf", "Source.pdf"] || error != nil {
            wrongs.append("an undisturbed export: \(found.map(\.path)), \(told), on disk \(String(describing: PDFFileStamp(target)))")
        }
        return wrongs.map { "\($0) [\(found.map(\.path).joined(separator: ", "))]" }
    }
}
