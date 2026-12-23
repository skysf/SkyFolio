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
        // 同一张图用在很多页上，内存里也只有一份，不然 100 页乘 40 MB 就是 4 GB。
        let places = Set((draft?.markups ?? []).compactMap { mark -> UnsafeRawPointer? in
            if case .image(let data) = mark.content { data.withUnsafeBytes { $0.baseAddress } } else { nil }
        })
        checkEqual(places.count, 1, "both pages share one copy of the photo in memory")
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

    group("pdf drafts: moving a photo neither rewrites nor rereads it") {
        let folder = try makeTemporaryDirectory(), file = folder.appendingPathComponent("Guide.pdf")
        let store = PDFDraftStore(root: folder.appendingPathComponent("Drafts"))
        // 40 MB 的「照片」盖在每一页上：存草稿只看字节，不解码。
        let photo = Data(repeating: 7, count: 40_000_000)
        try store.save((0..<100).map { PDFMarkup(page: $0, frame: CGRect(x: 0, y: 0, width: 10, height: 10), content: .image(photo)) }, for: file, source: source)
        let saved = try draftURL(store, "draft.json").deletingLastPathComponent()
        let name = try draftFiles(store).first { $0 != "draft.json" } ?? ""
        let before = try FileManager.default.attributesOfItem(atPath: saved.appendingPathComponent(name).path)[.systemFileNumber] as? Int
        let unopened = PDFDraftStore.photoReads
        var moved = try store.load(for: file, source: source)?.markups ?? []
        checkEqual(moved.count, 100)
        checkEqual(PDFDraftStore.photoReads - unopened, 1, "opening reads a photo used on 100 pages once")
        moved[0].frame.origin.x = 49
        let start = Date()
        try store.save(moved, for: file, source: source)
        let seconds = Date().timeIntervalSince(start)
        moved[0].frame.origin.x = 50
        try store.save(moved, for: file, source: source)
        let after = try FileManager.default.attributesOfItem(atPath: saved.appendingPathComponent(name).path)[.systemFileNumber] as? Int
        checkEqual(after, before, "same file on disk")
        checkEqual(PDFDraftStore.photoReads - unopened, 1, "saving after a drag reads nothing back")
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
        func photoURL(_ store: PDFDraftStore) throws -> URL { try draftURL(store, draftFiles(store).first { $0 != "draft.json" } ?? "") }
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
            ("photo missing", { try FileManager.default.removeItem(at: photoURL($0)) }),
            ("photo changed", { try Data("x".utf8).write(to: photoURL($0)) }),
            ("photo changed, same size", { try spoil(photoURL($0)) })
        ]
        for (name, break_) in damage {
            // 接着加的可能是别的标注，也可能正是坏掉的那张照片：旧草稿里的文字用户照样没见过，不能因为照片补上了就盖掉。
            for added in [marks[0], marks[1]] {
                try damaged { store, file in
                    try break_(store)
                    checkThrows(PDFDraftError.unreadable) { try store.load(for: file, source: source) }
                    let old = try contents(draftURL(store, "draft.json").deletingLastPathComponent())
                    // 用户照样能接着加标注；坏的那份挪到一边，不删。
                    try store.save([added], for: file, source: source)
                    checkEqual(try store.load(for: file, source: source)?.markups, [added], "\(name): new markup still saves")
                    checkEqual(try setAside(store, "unreadable").map(contents), [old], "\(name): the whole old draft is kept")
                    // 之后照常存，不会每次都再挪一份。
                    try store.save([added, marks[2]], for: file, source: source)
                    checkEqual(try setAside(store, "unreadable").count, 1, "\(name): set aside once")
                }
            }
        }
        // 打开时读不出来、保存时又好了（磁盘刚才没接好）：用户没见过里面的标注，也不能盖。
        try damaged { store, file in
            let photo = try photoURL(store), away = store.root.deletingLastPathComponent().appendingPathComponent("away")
            let old = try contents(photo.deletingLastPathComponent())
            try FileManager.default.moveItem(at: photo, to: away)
            checkThrows(PDFDraftError.unreadable) { try store.load(for: file, source: source) }
            try FileManager.default.moveItem(at: away, to: photo)
            try store.save([marks[0]], for: file, source: source)
            checkEqual(try setAside(store, "unreadable").map(contents), [old], "readable again: still not overwritten")
        }
        // 第一次存到一半断电：只有图片，没有说明。
        try damaged { store, file in
            try FileManager.default.removeItem(at: draftURL(store, "draft.json"))
            check(try store.load(for: file, source: source) == nil, "photos without a manifest are not a draft")
        }
    }

    group("pdf drafts: a photo damaged while the PDF is open is written again") {
        let other = cornerImage(type: "public.png", width: 60)
        let open = marks + [PDFMarkup(page: 3, frame: CGRect(x: 5, y: 6, width: 30, height: 20), content: .image(other))]
        let damage: [(String, (URL) throws -> Void)] = [
            ("changed, same size", spoil), ("gone", { try FileManager.default.removeItem(at: $0) }), ("emptied", { try Data().write(to: $0) })
        ]
        for (name, break_) in damage {
            let folder = try makeTemporaryDirectory(), file = folder.appendingPathComponent("Guide.pdf")
            let store = PDFDraftStore(root: folder.appendingPathComponent("Drafts"))
            try store.save(open, for: file, source: source)
            var held = try store.load(for: file, source: source)?.markups ?? []
            for photo in try draftFiles(store) where photo != "draft.json" { try break_(draftURL(store, photo)) }
            held[1].frame.origin.x = 77
            try store.save(held, for: file, source: source)
            checkEqual(try store.load(for: file, source: source)?.markups, held, "\(name): saving puts the good photos back")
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

    group("pdf drafts: a file without markup never takes over another file's") {
        let folder = try makeTemporaryDirectory(), fm = FileManager.default
        let store = PDFDraftStore(root: folder.appendingPathComponent("Drafts"))
        // 两份内容一样的空白合同，只在 filled 上填了名字和金额。它被删掉，blank 改成了它的名字。
        let blank = folder.appendingPathComponent("Blank.pdf"), filled = folder.appendingPathComponent("Filled.pdf")
        for contract in [blank, filled] { try source.write(to: contract) }
        try store.save(marks, for: filled, source: source)
        let theirs = try contents(draftURL(store, "draft.json").deletingLastPathComponent())
        try fm.removeItem(at: filled)
        try fm.moveItem(at: blank, to: filled)
        try store.move(from: blank, to: filled)
        check(try store.load(for: filled, source: source) == nil, "opens without the other contract's markup")
        checkEqual(try setAside(store, "replaced").map(contents), [theirs], "which is kept whole")
        // 手机上每次打开都可能再说一遍「这份以前叫 Blank」。它这时已经有自己的草稿，不能当成别人的挪走。
        try store.save([marks[2]], for: filled, source: source)
        try store.move(from: blank, to: filled)
        checkEqual(try store.load(for: filled, source: source)?.markups, [marks[2]], "hearing about the same move again keeps its own draft")
        checkEqual(try setAside(store, "replaced").count, 1)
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

/// 挪到一边的草稿文件夹。
private func setAside(_ store: PDFDraftStore, _ reason: String) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: store.root, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.contains(reason) }
}

private func contents(_ folder: URL) throws -> [String: Data] {
    try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        .reduce(into: [:]) { $0[$1.lastPathComponent] = try Data(contentsOf: $1) }
}

/// 改掉中间几个字节，大小不变，修改时间也拨回原来的：只看大小和日期的核对发现不了。
private func spoil(_ url: URL) throws {
    let modified = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date ?? .now
    let handle = try FileHandle(forWritingTo: url)
    try handle.seek(toOffset: handle.seekToEnd() / 2)
    try handle.write(contentsOf: Data([0xDE, 0xAD, 0xBE, 0xEF]))
    try handle.close()
    try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
}
