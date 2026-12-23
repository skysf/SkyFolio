import AppKit
import SkySheetFiles

/// 整窗截图（--snapshot-workspace）：离屏拍出整个工作区；WKWebView 画在别的进程里，补上来的预览真有字；
/// 不碰真实状态（项目清单、版本历史、AI 客户端配置都在临时目录或内存里，文档不进 NSDocumentController），输入文件一字不变。
@MainActor
func workspaceSnapshotChecks() async {
    Checks.currentGroup = "workspace: offscreen whole-window snapshot"
    let previousOverride = SafetyFolders.applicationSupportOverride
    let previousClients = AIClientDirectory.snapshotClients
    defer {
        SafetyFolders.applicationSupportOverride = previousOverride
        AIClientDirectory.snapshotClients = previousClients
    }
    do {
        let root = try makeTemporaryDirectory()
        let project = root.appendingPathComponent("Snapshot Project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        for (fixture, name) in [("loan.xlsx", "Loan.xlsx"), ("Documents/Preview.md", "Notes.md"), ("Documents/WordTable.docx", "Plan.docx")] {
            try FileManager.default.copyItem(at: fixtureURL(fixture), to: project.appendingPathComponent(name))
        }
        try PDFSamples.plain(pages: 6).write(to: project.appendingPathComponent("Harbor.pdf"))
        let before = try folderContents(project)
        let documents = NSDocumentController.shared.documents.count
        let output = root.appendingPathComponent("never-written.png")
        AIClientDirectory.shared.resetLiveClientsForTesting()

        let scratch = root.appendingPathComponent("scratch", isDirectory: true)
        guard let request = WorkspaceSnapshotRequest(arguments: [
            "SkySheet", "--snapshot-workspace", project.path, "--snapshot-output", output.path,
            "--split", "Loan.xlsx|Notes.md", "--split-position", "0.5", "--size", "1200x760", "--ai-clients", "codex",
        ]) else {
            fail("workspace snapshot arguments not recognized")
            return
        }
        let shot = try await WorkspaceSnapshotRenderer.render(request, scratch: scratch)
        let scale = CGFloat(shot.bitmap.pixelsWide) / 1200
        check(scale >= 1 && CGFloat(shot.bitmap.pixelsHigh) == 760 * scale, "bitmap covers the requested window size")
        checkEqual(shot.webRects.count, 1, "the Markdown preview is the only web view in the split")
        for rect in shot.webRects {
            check(rect.width > 300 && rect.height > 300, "the preview pane is laid out (\(rect))")
            check(inkRatio(shot.bitmap, in: rect) > 0.005, "the preview pane has rendered text, not cacheDisplay's blank")
        }
        check(SafetyFolders.applicationSupport.path.hasPrefix(scratch.path), "history and backups point into the scratch folder")
        check(WorkspaceController.shared.store.catalogURL.path.hasPrefix(scratch.path), "the project list lives in the scratch folder")
        checkEqual(AIClientDirectory.shared.connectedKinds, [.codex], "the AI card shows only the named clients")
        checkEqual(NSDocumentController.shared.documents.count, documents, "snapshot documents stay out of the document controller")
        check(!FileManager.default.fileExists(atPath: output.path), "rendering alone writes no output file")

        // Word 走 Quick Look 生成的 HTML（qlmanage）。CI 机器上 Quick Look 不一定可用：没有预览只记警告，不判失败。
        let word = WorkspaceSnapshotRequest(arguments: [
            "SkySheet", "--snapshot-workspace", project.path, "--snapshot-output", output.path,
            "--open", "Plan.docx", "--size", "1200x760",
        ])
        do {
            if let word {
                let wordShot = try await WorkspaceSnapshotRenderer.render(word, scratch: root.appendingPathComponent("scratch-word"))
                checkEqual(wordShot.webRects.count, 1, "the Word pane is drawn from one web view")
                for rect in wordShot.webRects {
                    check(inkRatio(wordShot.bitmap, in: rect) > 0.003, "the Word pane has rendered text")
                }
            }
        } catch WorkspaceSnapshotError.quickLook(let name) {
            print("WARNING workspace snapshot: Quick Look produced no preview for \(name) on this machine")
        }
        // PDF 的页面在后台画：拍的时候已经画清楚，右边是正文页，左边缩略图也在。
        if let pdf = WorkspaceSnapshotRequest(arguments: [
            "SkySheet", "--snapshot-workspace", project.path, "--snapshot-output", output.path,
            "--open", "Loan.xlsx,Harbor.pdf", "--size", "1200x760",
        ]) {
            let pdfShot = try await WorkspaceSnapshotRenderer.render(pdf, scratch: root.appendingPathComponent("scratch-pdf"))
            check(inkRatio(pdfShot.bitmap, in: NSRect(x: 420, y: 120, width: 700, height: 400)) > 0.01, "the PDF page has rendered text")
            check(inkRatio(pdfShot.bitmap, in: NSRect(x: 245, y: 90, width: 110, height: 160)) > 0.005, "the page thumbnails are drawn")
        } else {
            fail("PDF snapshot arguments not recognized")
        }
        checkEqual(try folderContents(project), before, "project files are unchanged and nothing was added")
    } catch {
        fail("workspace snapshot failed: \(error)")
    }
}

private func folderContents(_ folder: URL) throws -> [String: Data] {
    var contents: [String: Data] = [:]
    for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
        contents[name] = try Data(contentsOf: folder.appendingPathComponent(name))
    }
    return contents
}

/// 这块区域里和底色明显不同的像素占多少（rect 用点、左上角为原点）。空白的网页区域是 0。
@MainActor
private func inkRatio(_ bitmap: NSBitmapImageRep, in rect: NSRect) -> Double {
    guard let image = bitmap.cgImage else { return 0 }
    let scale = CGFloat(image.width) / bitmap.size.width
    let pixels = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral
    guard let crop = image.cropping(to: pixels), crop.width > 0, crop.height > 0 else { return 0 }
    let width = crop.width, height = crop.height
    var data = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    guard drawn else { return 0 }
    var counts: [UInt32: Int] = [:]
    for index in stride(from: 0, to: data.count, by: 4) {
        counts[UInt32(data[index]) << 16 | UInt32(data[index + 1]) << 8 | UInt32(data[index + 2]), default: 0] += 1
    }
    guard let background = counts.max(by: { $0.value < $1.value })?.key else { return 0 }
    func distance(_ a: UInt32, _ b: UInt32) -> Int {
        [16, 8, 0].reduce(0) { $0 + abs(Int((a >> UInt32($1)) & 0xFF) - Int((b >> UInt32($1)) & 0xFF)) }
    }
    let ink = counts.filter { distance($0.key, background) > 96 }.values.reduce(0, +)
    return Double(ink) / Double(width * height)
}
