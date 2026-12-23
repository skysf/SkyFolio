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

    group("pdf drafts: changing only the letter case keeps the markup") {
        let folder = try makeTemporaryDirectory(), fm = FileManager.default
        let old = folder.appendingPathComponent("Guide.pdf"), new = folder.appendingPathComponent("guide.pdf")
        // 第一种是存草稿时看不到原文件（正好被挪开），没记下文件序号，只能照旧名字的写法找。
        for recorded in [false, true] {
            let store = PDFDraftStore(root: folder.appendingPathComponent("Drafts-\(recorded)"))
            if recorded { try source.write(to: old) }
            try store.save(marks, for: old, source: source)
            if recorded { try fm.moveItem(at: old, to: new) } else { try source.write(to: new) }
            try store.move(from: old, to: new)
            check((try? draftURL(store, "draft.json")) != nil, "one draft, not two")
            checkEqual(try store.load(for: new, source: source)?.markups, marks, "file number recorded: \(recorded)")
            try fm.removeItem(at: new)
        }
        // 改完名、宿主还没来说，又存了一次：后存的算数。之后清空标注，旧的那份不能再冒出来。
        let store = PDFDraftStore(root: folder.appendingPathComponent("Drafts-late"))
        try source.write(to: old)
        try store.save(marks, for: old, source: source)
        try fm.moveItem(at: old, to: new)
        try store.save([marks[2]], for: old, source: source)
        try store.move(from: old, to: new)
        checkEqual(try store.load(for: new, source: source)?.markups, [marks[2]], "the later save wins")
        try store.save([], for: new, source: source)
        check(try store.load(for: new, source: source) == nil, "and the earlier one does not come back")
    }

    group("pdf drafts: found again after the file moved while SkyFolio was closed") {
        /// 一份存好草稿的 Guide.pdf。body 里挪文件，再像重新打开 App 那样去读。
        func closed(_ body: (PDFDraftStore, URL, URL) throws -> Void) throws {
            let folder = try makeTemporaryDirectory(), file = folder.appendingPathComponent("Guide.pdf")
            let store = PDFDraftStore(root: folder.appendingPathComponent("Drafts"))
            try source.write(to: file)
            try store.save(marks, for: file, source: source)
            try body(store, file, folder)
        }
        let fm = FileManager.default
        try closed { store, file, folder in
            let shelf = folder.appendingPathComponent("书架"), moved = shelf.appendingPathComponent("Harbor 港口.pdf")
            try fm.createDirectory(at: shelf, withIntermediateDirectories: true)
            try fm.moveItem(at: file, to: moved)
            let draft = try store.load(for: moved, source: source)
            checkEqual(draft?.markups, marks, "renamed and moved")
            checkEqual(draft?.sourceChanged, false)
            check((try? draftURL(store, "draft.json")) != nil, "moved over, not copied")
            // 再改一次名，旧名字下又有了别的文件：草稿记的位置得跟着更新，才知道原来那里已经空了。
            try source.write(to: file)
            let again = folder.appendingPathComponent("Again.pdf")
            try fm.moveItem(at: moved, to: again)
            checkEqual(try store.load(for: again, source: source)?.markups, marks, "moved a second time")
            check(try store.load(for: file, source: source) == nil, "a new file at the first name has none")
            // 清空以后就是没有了，换个名字也不会冒出来。
            try store.save([], for: again, source: source)
            try fm.moveItem(at: again, to: moved)
            check(try store.load(for: moved, source: source) == nil, "cleared markup stays cleared")
        }
        try closed { store, file, folder in
            let renamed = folder.appendingPathComponent("guide.pdf")
            try fm.moveItem(at: file, to: renamed)
            checkEqual(try store.load(for: renamed, source: source)?.markups, marks, "only the letter case changed")
        }
        try closed { store, file, folder in
            let renamed = folder.appendingPathComponent("Changed.pdf")
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("more".utf8))
            try handle.close()
            try fm.moveItem(at: file, to: renamed)
            let draft = try store.load(for: renamed, source: Data(contentsOf: renamed))
            checkEqual(draft?.markups, marks, "edited, then renamed")
            checkEqual(draft?.sourceChanged, true, "and the user is asked to check positions")
        }
        // 目标名字下有一份别的文件留下的草稿：挪过来的文件用自己的，那份挪到一边。
        try closed { store, file, folder in
            let other = folder.appendingPathComponent("Other.pdf")
            try source.write(to: other)
            try store.save([marks[0]], for: other, source: source)
            try fm.removeItem(at: other)
            try fm.moveItem(at: file, to: other)
            checkEqual(try store.load(for: other, source: source)?.markups, marks, "its own draft, not the one left by the replaced file")
            checkEqual(try setAside(store, "replaced").count, 1)
        }
        // 图片坏了的草稿也要跟过来、照实报错，不能当成没有。
        try closed { store, file, folder in
            let renamed = folder.appendingPathComponent("Damaged.pdf")
            try spoil(draftURL(store, draftFiles(store).first { $0 != "draft.json" } ?? ""))
            try fm.moveItem(at: file, to: renamed)
            checkThrows(PDFDraftError.unreadable) { try store.load(for: renamed, source: source) }
        }
    }

    group("pdf drafts: a replaced PDF stays unconfirmed until the user accepts it") {
        let fm = FileManager.default, newer = Data("%PDF another version".utf8)
        /// 存过草稿的 Guide.pdf 被别的程序整份换掉（磁盘上是另一个文件了），用户还没确认，宿主传 nil 又存了一次。
        func replaced(_ body: (PDFDraftStore, URL, URL) throws -> Void) throws {
            let folder = try makeTemporaryDirectory(), file = folder.appendingPathComponent("Guide.pdf"), old = folder.appendingPathComponent("Old version.pdf")
            let store = PDFDraftStore(root: folder.appendingPathComponent("Drafts"))
            try source.write(to: file)
            try store.save(marks, for: file, source: source)
            try fm.moveItem(at: file, to: old)
            try newer.write(to: file)
            try store.save([marks[2], marks[0]], for: file, source: nil)
            try body(store, file, old)
        }
        try replaced { store, file, old in
            // 每次重开都还提示，再存几次也一样；标注还在原来的页上。
            for _ in 0..<2 {
                let draft = try store.load(for: file, source: newer)
                checkEqual(draft?.sourceChanged, true, "still asks after reopening")
                checkEqual(draft?.markups, [marks[2], marks[0]])
                checkEqual(draft?.markups.map(\.page), [1, 2], "on the pages they were added to")
                try store.save(draft?.markups ?? [], for: file, source: nil)
            }
            checkEqual(try store.load(for: file, source: source)?.sourceChanged, false, "the version it was made for still counts as confirmed")
            // 确认了：记成现在这一版，不再提示。
            try store.save([marks[2]], for: file, source: newer)
            let accepted = try store.load(for: file, source: newer)
            checkEqual(accepted?.sourceChanged, false, "no more asking once accepted")
            checkEqual(accepted?.markups, [marks[2]])
            // 从这时起草稿认的是新文件：关着时改了名也找得到，旧版那个文件拿不到。
            let renamed = file.deletingLastPathComponent().appendingPathComponent("Renamed.pdf")
            try fm.moveItem(at: file, to: renamed)
            check(try store.load(for: old, source: source) == nil, "the old version has no draft any more")
            checkEqual(try store.load(for: renamed, source: newer)?.markups, [marks[2]], "the accepted file is followed")
        }
        try replaced { store, file, _ in
            // 还没确认就在开着的时候改名：跟着走，照样提示。
            let renamed = file.deletingLastPathComponent().appendingPathComponent("Renamed.pdf")
            try fm.moveItem(at: file, to: renamed)
            try store.move(from: file, to: renamed)
            let draft = try store.load(for: renamed, source: newer)
            checkEqual(draft?.markups, [marks[2], marks[0]], "renamed while open")
            checkEqual(draft?.sourceChanged, true)
        }
        try replaced { store, file, old in
            // 草稿认的仍然是旧版那个文件：新文件挪走了，没确认过，不能跟着新文件走；旧版打开就是它的。
            let renamed = file.deletingLastPathComponent().appendingPathComponent("Renamed.pdf")
            try fm.moveItem(at: file, to: renamed)
            check(try store.load(for: renamed, source: newer) == nil, "an unconfirmed file does not own the draft")
            let draft = try store.load(for: old, source: source)
            checkEqual(draft?.markups, [marks[2], marks[0]], "the version it was made for does")
            checkEqual(draft?.sourceChanged, false)
        }
        try replaced { store, file, _ in
            // 图片坏了、整份重写时，也不能忘了是照哪一版摆的。
            try spoil(draftURL(store, draftFiles(store).first { $0 != "draft.json" } ?? ""))
            try store.save(marks, for: file, source: nil)
            checkEqual(try store.load(for: file, source: newer)?.sourceChanged, true)
            checkEqual(try store.load(for: file, source: source)?.sourceChanged, false, "rewriting a damaged draft keeps the version")
        }
        // 从来没存过就传 nil：对不上任何文件，问到确认为止。
        let folder = try makeTemporaryDirectory(), file = folder.appendingPathComponent("New.pdf")
        let store = PDFDraftStore(root: folder.appendingPathComponent("Drafts"))
        try newer.write(to: file)
        try store.save(marks, for: file, source: nil)
        for bytes in [newer, source, Data()] { checkEqual(try store.load(for: file, source: bytes)?.sourceChanged, true, "matches no file") }
        // 只改了大小写、还没确认时又存过：后存的算数，照样提示。
        let cased = folder.appendingPathComponent("new.pdf")
        try fm.moveItem(at: file, to: cased)
        try store.save([marks[0]], for: file, source: nil)
        try store.move(from: file, to: cased)
        checkEqual(try store.load(for: cased, source: newer)?.markups, [marks[0]], "letter case changed before accepting")
        checkEqual(try store.load(for: cased, source: newer)?.sourceChanged, true)
        try store.save([marks[0]], for: cased, source: newer)
        checkEqual(try store.load(for: cased, source: newer)?.sourceChanged, false)
    }

    group("pdf drafts: a copy never gets the original's markup") {
        let folder = try makeTemporaryDirectory(), fm = FileManager.default
        let store = PDFDraftStore(root: folder.appendingPathComponent("Drafts"))
        let file = folder.appendingPathComponent("Contract.pdf"), copy = folder.appendingPathComponent("Contract copy.pdf")
        let link = folder.appendingPathComponent("Link.pdf"), backup = folder.appendingPathComponent("Backup.pdf")
        try source.write(to: file)
        try store.save(marks, for: file, source: source)
        // 访达的「复制」连创建时间都一样，内容也一样，只有序号不同。
        try fm.copyItem(at: file, to: copy)
        check(try store.load(for: copy, source: source) == nil, "while the original is there")
        try fm.linkItem(at: file, to: link)
        check(try store.load(for: link, source: source) == nil, "a second name for a file that is still there")
        checkEqual(try store.load(for: file, source: source)?.markups, marks, "the original keeps its markup")
        try fm.removeItem(at: link)
        // 有的程序存文件时把原来那份改名当备份，在原处写新的：标注留给原处的那份。
        try fm.moveItem(at: file, to: backup)
        try source.write(to: file)
        check(try store.load(for: backup, source: source) == nil, "a new file took the original's place")
        checkEqual(try store.load(for: file, source: source)?.markups, marks, "and keeps the markup")
        try fm.removeItem(at: file)
        check(try store.load(for: copy, source: source) == nil, "nor after the original was deleted")
    }

    group("pdf drafts: opening stays quick with thousands of drafts") {
        let folder = try makeTemporaryDirectory(), fm = FileManager.default
        let store = PDFDraftStore(root: folder.appendingPathComponent("Drafts"))
        let file = folder.appendingPathComponent("Guide.pdf"), renamed = folder.appendingPathComponent("Renamed.pdf"), plain = folder.appendingPathComponent("Plain.pdf")
        for url in [file, plain] { try source.write(to: url) }
        try store.save((0..<20).map { PDFMarkup(page: $0, frame: marks[0].frame, content: marks[0].content) }, for: file, source: source)
        let draft = try String(contentsOf: draftURL(store, "draft.json"), encoding: .utf8)
        let number = try "\"number\":\(fm.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int ?? 0)"
        check(draft.contains(number), "test setup")
        for index in 0..<3000 {
            let other = store.root.appendingPathComponent(String(format: "%064x", index))
            try fm.createDirectory(at: other, withIntermediateDirectories: true)
            try Data(draft.replacingOccurrences(of: number, with: "\"number\":\(index)").utf8).write(to: other.appendingPathComponent("draft.json"))
        }
        let start = Date()
        check(try store.load(for: plain, source: source) == nil, "a PDF without markup")
        let seconds = Date().timeIntervalSince(start)
        check(seconds < 1, "looking through 3000 drafts took \(seconds) s")
        try fm.moveItem(at: file, to: renamed)
        checkEqual(try store.load(for: renamed, source: source)?.markups.count, 20, "and the right one is still found")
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
