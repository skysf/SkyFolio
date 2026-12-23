import CoreGraphics
import Foundation
import SkyPDF

@MainActor
func pdfDraftChecks() {
    let source = Data("%PDF original".utf8)
    let photo = cornerImage(type: "public.png")
    let marks = [
        PDFMarkup(page: 2, frame: CGRect(x: 10.5, y: 20.25, width: 200, height: 44),
                  content: .text(PDFMarkupText(string: "Pilot 引航\n第二行", fontSize: 24, color: PDFMarkupColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 0.5)))),
        PDFMarkup(page: 0, frame: CGRect(x: 1, y: 2, width: 80, height: 40), content: .image(photo)),
        PDFMarkup(page: 1, frame: CGRect(x: 3, y: 4, width: 40, height: 20), content: .image(photo))
    ]

    group("pdf drafts: come back exactly, notice a changed PDF, empty means gone") {
        let folder = try makeTemporaryDirectory(), file = folder.appendingPathComponent("Guide.pdf")
        try source.write(to: file)
        let store = PDFDraftStore(root: folder.appendingPathComponent("Drafts"))
        check(try store.load(for: file, source: source) == nil, "no draft yet")
        try store.save([], for: file, source: source)
        check(!FileManager.default.fileExists(atPath: store.root.path), "nothing to save writes nothing")
        try store.save(marks, for: file, source: source)
        let draft = try store.load(for: file, source: source)
        checkEqual(draft?.markups, marks)
        checkEqual(draft?.sourceChanged, false)
        checkEqual(try store.load(for: file, source: source + Data([0]))?.sourceChanged, true, "the PDF changed")
        checkEqual(try store.load(for: folder.appendingPathComponent("Other.pdf"), source: source)?.markups, nil, "another file")
        checkEqual(try draftFiles(store).filter { $0 != "draft.json" }.count, 1, "the same photo is stored once")
        checkEqual(try Data(contentsOf: file), source, "the PDF itself")

        try store.save([marks[0]], for: file, source: source)
        checkEqual(try draftFiles(store), ["draft.json"], "photos no longer used are removed")
        try store.save([], for: file, source: source)
        check(try store.load(for: file, source: source) == nil, "empty deletes the draft")
        checkEqual(try draftFiles(store), [])
    }

    group("pdf drafts: moving a photo does not rewrite it") {
        let folder = try makeTemporaryDirectory(), file = folder.appendingPathComponent("Guide.pdf")
        let store = PDFDraftStore(root: folder.appendingPathComponent("Drafts"))
        // 40 MB 的「照片」：存草稿只看字节，不解码。
        var moved = [PDFMarkup(page: 0, frame: CGRect(x: 0, y: 0, width: 10, height: 10), content: .image(Data(repeating: 7, count: 40_000_000)))]
        try store.save(moved, for: file, source: source)
        let saved = try draftURL(store, "draft.json").deletingLastPathComponent()
        let name = try draftFiles(store).first { $0 != "draft.json" } ?? ""
        let before = try FileManager.default.attributesOfItem(atPath: saved.appendingPathComponent(name).path)[.systemFileNumber] as? Int
        moved[0].frame.origin.x = 50
        let start = Date()
        try store.save(moved, for: file, source: source)
        let seconds = Date().timeIntervalSince(start)
        let after = try FileManager.default.attributesOfItem(atPath: saved.appendingPathComponent(name).path)[.systemFileNumber] as? Int
        checkEqual(after, before, "same file on disk")
        check(seconds < 1, "saving after a drag took \(seconds) s")
        checkEqual(try store.load(for: file, source: source)?.markups.first?.frame.minX, 50)
    }

    group("pdf drafts: unreadable drafts are reported and never overwritten") {
        func damaged(_ body: (PDFDraftStore, URL) throws -> Void) throws {
            let folder = try makeTemporaryDirectory(), file = folder.appendingPathComponent("Guide.pdf")
            let store = PDFDraftStore(root: folder.appendingPathComponent("Drafts"))
            try store.save(marks, for: file, source: source)
            try body(store, file)
        }
        let damage: [(String, (PDFDraftStore) throws -> Void)] = [
            ("cut short", { store in
                let url = try draftURL(store, "draft.json"), data = try Data(contentsOf: url)
                try data.prefix(data.count / 2).write(to: url)
            }),
            ("empty file", { try Data().write(to: draftURL($0, "draft.json")) }),
            ("newer version", { store in
                let url = try draftURL(store, "draft.json")
                let text = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "\"version\":1", with: "\"version\":2")
                check(text.contains("\"version\":2"), "test setup")
                try Data(text.utf8).write(to: url)
            }),
            ("photo missing", { store in
                try FileManager.default.removeItem(at: draftURL(store, draftFiles(store).first { $0 != "draft.json" } ?? ""))
            }),
            ("photo changed", { store in
                try Data("x".utf8).write(to: draftURL(store, draftFiles(store).first { $0 != "draft.json" } ?? ""))
            })
        ]
        for (name, break_) in damage {
            try damaged { store, file in
                try break_(store)
                checkThrows(PDFDraftError.unreadable) { try store.load(for: file, source: source) }
                let manifest = try Data(contentsOf: draftURL(store, "draft.json"))
                // 用户照样能接着加标注；坏的那份挪到一边，不删。
                try store.save([marks[0]], for: file, source: source)
                checkEqual(try store.load(for: file, source: source)?.markups, [marks[0]], "\(name): new markup still saves")
                guard !name.hasPrefix("photo") else { return }
                let kept = try FileManager.default.contentsOfDirectory(at: store.root, includingPropertiesForKeys: nil)
                    .filter { $0.lastPathComponent.contains("unreadable") }
                checkEqual(try kept.first.map { try Data(contentsOf: $0.appendingPathComponent("draft.json")) }, manifest, "\(name): old draft kept")
            }
        }
        // 第一次存到一半断电：只有图片，没有说明。
        try damaged { store, file in
            try FileManager.default.removeItem(at: draftURL(store, "draft.json"))
            check(try store.load(for: file, source: source) == nil, "photos without a manifest are not a draft")
        }
    }

    group("pdf drafts: follow the file, and survive a moved home folder") {
        let folder = try makeTemporaryDirectory(), fm = FileManager.default
        let store = PDFDraftStore(root: folder.appendingPathComponent("Drafts"))
        let old = folder.appendingPathComponent("Old.pdf"), new = folder.appendingPathComponent("港口 New.pdf")
        try source.write(to: old)
        try store.save(marks, for: old, source: source)
        try fm.moveItem(at: old, to: new)
        // 旧文件这时已经不在了，/private/var 和 /var 两种写法都要认得。
        try store.move(from: URL(fileURLWithPath: "/private" + old.path), to: new)
        checkEqual(try store.load(for: new, source: source)?.markups, marks, "after a rename")
        check(try store.load(for: old, source: source) == nil, "nothing left at the old name")
        try store.move(from: old, to: new)
        checkEqual(try store.load(for: new, source: source)?.markups, marks, "moving again changes nothing")
        let link = folder.appendingPathComponent("Link.pdf")
        try fm.createSymbolicLink(at: link, withDestinationURL: new)
        checkEqual(try store.load(for: link, source: source)?.markups, marks, "through a symbolic link")

        let replaced = folder.appendingPathComponent("Replaced.pdf")
        try store.save([marks[0]], for: replaced, source: source)
        try store.move(from: new, to: replaced)
        checkEqual(try store.load(for: replaced, source: source)?.markups, marks, "the moved file's draft wins")

        // iOS 更新 App 以后沙盒换了地方，相对位置不变。
        let homes = [folder.appendingPathComponent("Container-A"), folder.appendingPathComponent("Container-B")]
        for home in homes {
            try fm.createDirectory(at: home.appendingPathComponent("Documents"), withIntermediateDirectories: true)
            try source.write(to: home.appendingPathComponent("Documents/Guide.pdf"))
        }
        let drafts = folder.appendingPathComponent("AppDrafts")
        try PDFDraftStore(root: drafts, home: homes[0]).save(marks, for: homes[0].appendingPathComponent("Documents/Guide.pdf"), source: source)
        checkEqual(try PDFDraftStore(root: drafts, home: homes[1]).load(for: homes[1].appendingPathComponent("Documents/Guide.pdf"), source: source)?.markups,
                   marks, "same relative path in a new container")
        check(try PDFDraftStore(root: drafts, home: homes[1]).load(for: homes[0].appendingPathComponent("Documents/Guide.pdf"), source: source) == nil,
              "outside the home folder the full path counts")
    }
}

/// 唯一那份草稿文件夹里的文件名。
private func draftFiles(_ store: PDFDraftStore) throws -> [String] {
    let fm = FileManager.default
    return try fm.contentsOfDirectory(at: store.root, includingPropertiesForKeys: nil).flatMap { try fm.contentsOfDirectory(atPath: $0.path) }.sorted()
}

private func draftURL(_ store: PDFDraftStore, _ name: String) throws -> URL {
    let folders = try FileManager.default.contentsOfDirectory(at: store.root, includingPropertiesForKeys: nil)
    guard folders.count == 1 else { throw CocoaError(.fileNoSuchFile) }
    return folders[0].appendingPathComponent(name)
}
