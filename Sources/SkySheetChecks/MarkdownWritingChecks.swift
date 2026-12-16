import Foundation
import SkySheetFiles
import SkyText

@MainActor
func markdownWritingChecks() {
    group("markdown writing: lossless by encoding, BOM, line endings and trailing newline") {
        let encodings: [(String.Encoding, [UInt8])] = [
            (.utf8, []), (.utf8, [0xEF, 0xBB, 0xBF]), (.utf16LittleEndian, [0xFF, 0xFE]),
            (.utf16BigEndian, [0xFE, 0xFF]), (TextEncodingSniffer.gb18030, [])
        ]
        let root = try makeTemporaryDirectory()
        var index = 0
        for (encoding, bom) in encodings {
            for (first, second) in [("\n", "\n"), ("\r", "\r"), ("\r\n", "\r\n"), ("\r\n", "\n")] {
                for final in ["", second] {
                    index += 1
                    let before = "中文🌙" + first + "e\u{301} B" + second + "end" + final
                    let after = "中文🌙" + first + "e\u{301} C" + second + "end" + final
                    let bytes = Data(bom) + before.data(using: encoding)!
                    var source = try OriginalText(bytes)
                    let url = root.appendingPathComponent("\(index).md")
                    try TextAutosave.saveNew(source, to: url)
                    checkEqual(try Data(contentsOf: url), bytes)
                    checkEqual(source.format.encoding, encoding)
                    checkEqual(source.returnKey, first == second ? first : "\n")
                    let range = (before as NSString).range(of: "B")
                    try source.replace(range, with: "C")
                    checkEqual(source.bytes, Data(bom) + after.data(using: encoding)!)
                    try source.verify(source.bytes)
                    do {
                        try source.verify(bytes)
                        fail("accepted different bytes")
                    } catch OriginalText.Issue.verificationFailed {}
                }
            }
        }
        let doubleBOM = Data("\u{FEFF}\u{FEFF}A".utf8)
        var text = try OriginalText(doubleBOM)
        checkEqual(Array(text.text.utf8), Array("\u{FEFF}A".utf8))
        try text.replace(NSRange(location: 1, length: 1), with: "B")
        checkEqual(text.bytes, Data("\u{FEFF}\u{FEFF}B".utf8))
        let separateMark = try OriginalText(Data("e\u{301}".utf8))
        checkEqual(try separateMark.substring(in: NSRange(location: 1, length: 1)), "\u{301}")
        do {
            _ = try OriginalText(Data([0xFF, 0xFE, 0x41, 0x00, 0x42]))
            fail("ignored an incomplete UTF-16 code unit")
        } catch OriginalText.Issue.unreadable {}
        let legacy = TextEncodingSniffer.gb18030
        var gb = try OriginalText(Data([0xC2, 0xA1, 0xD6, 0xD0]))
        try gb.replace(NSRange(location: 1, length: 1), with: "")
        checkEqual(gb.text, "隆")
        let ambiguous = root.appendingPathComponent("Ambiguous.md")
        let history = WorkbookHistory(file: ambiguous, root: root.appendingPathComponent("History"))
        try TextAutosave.saveNew(gb, to: ambiguous, history: history)
        checkEqual(try history.latestText(matching: Data(contentsOf: ambiguous))?.text, "隆")
        try gb.replace(NSRange(location: 0, length: 0), with: "\u{FEFF}")
        checkEqual(gb.format.encoding, legacy)
        try gb.verify(gb.bytes)
        var emoji = try OriginalText(Data("🌙".utf8))
        do {
            try emoji.replace(NSRange(location: 1, length: 1), with: "")
            fail("accepted half a surrogate pair")
        } catch OriginalText.Issue.invalidRange {}
    }

    group("markdown writing: atomic steps, conflict, history and recovery") {
        let root = try makeTemporaryDirectory()
        let file = root.appendingPathComponent("Notes.md")
        let alias = root.appendingPathComponent("Alias.md")
        let store = RecoveryStore(root: root.appendingPathComponent("Recovery"))
        let history = WorkbookHistory(file: file, root: root.appendingPathComponent("History"))
        let backups = BackupStore(root: root.appendingPathComponent("Backups"))
        let fm = FileManager.default
        let original = try OriginalText(Data("# Here\r\n".utf8))
        try original.bytes.write(to: file)
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        try fm.createSymbolicLink(at: alias, withDestinationURL: file)
        let autosave = TextAutosave(url: alias, source: original, history: history, backups: backups)
        autosave.submit(.init("Same bytes", source: original)) { _ in }
        check(autosave.flush()?.error == nil, "no-op write")
        check(backups.backups(of: file).isEmpty, "no overwrite has occurred")
        var source = original
        try source.replace(NSRange(location: 2, length: 4), with: "One")
        autosave.submit(.init("First step", source: source)) { _ in }
        try source.replace(NSRange(location: 2, length: 3), with: "Two")
        autosave.submit(.init("Second step", source: source)) { _ in }
        check(autosave.flush()?.error == nil, "write the queued changes")
        checkEqual(try Data(contentsOf: file), source.bytes)
        checkEqual(try fm.destinationOfSymbolicLink(atPath: alias.path), file.path)
        checkEqual(try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o640)
        checkEqual(backups.backups(of: file).count, 1)
        let external = Data("# Changed externally\n".utf8)
        try external.write(to: file)
        try source.replace(NSRange(location: 2, length: 3), with: "Three")
        autosave.submit(.init("Third step", source: source)) { _ in }
        guard let conflict = autosave.flush()?.error as? TextAutosave.Conflict else {
            return fail("failed to detect the external write")
        }
        checkEqual(try Data(contentsOf: file), external)
        let versions = try history.versions()
        checkEqual(versions.map(\.title), ["Third step", "Second step", "First step", "Same bytes", "Opened Version"])
        checkEqual(try history.loadText(versions[0]).bytes, source.bytes)
        checkEqual(try history.loadText(versions[4]).bytes, original.bytes)
        let entry = RecoveryStore.Entry(id: UUID(), originalPath: file.path, displayName: "Notes", savedAt: Date(),
                                        textFormat: source.format)
        try store.save(source.bytes, entry: entry)
        guard let restored = store.entries().first else { return fail("missing recovery entry") }
        checkEqual(restored.textFormat, source.format)
        checkEqual(try OriginalText(Data(contentsOf: store.dataURL(restored)), format: restored.textFormat!).bytes, source.bytes)
        let newFormat = try OriginalText(Data([0xFF, 0xFE, 0x41, 0x00]))
        let newEntry = RecoveryStore.Entry(id: entry.id, originalPath: file.path, displayName: "Notes", savedAt: Date(),
                                           textFormat: newFormat.format)
        try store.save(newFormat.bytes, entry: newEntry)
        guard let newVersion = store.entries().first else { return fail("new recovery entry") }
        check(store.dataURL(restored) != store.dataURL(newVersion), "new encoding publishes a new recovery payload")
        checkEqual(try Data(contentsOf: store.dataURL(newVersion)), newFormat.bytes)
        store.remove(entry.id)
        check(store.entries().isEmpty, "remove the recovered copy")
        let later = Data("# Changed again\n".utf8)
        try later.write(to: file)
        guard let second = autosave.flush(overwriting: conflict)?.error as? TextAutosave.Conflict else {
            return fail("overwrite used stale permission")
        }
        checkEqual(try Data(contentsOf: file), later)
        check(autosave.flush(overwriting: second)?.error == nil, "retry with the current external baseline")
        checkEqual(try Data(contentsOf: file), source.bytes)
        let backupContents = try backups.backups(of: file).map { try Data(contentsOf: $0) }
        check(backupContents.contains(later), "external bytes backed up before they are replaced")
        do {
            try TextAutosave.saveNew(original, to: file)
            fail("save-as overwrote an existing file")
        } catch is TextAutosave.Conflict {}
        checkEqual(try Data(contentsOf: file), source.bytes)
        let other = root.appendingPathComponent("Elsewhere.md")
        try source.bytes.write(to: other)
        try fm.removeItem(at: alias)
        try fm.createSymbolicLink(at: alias, withDestinationURL: other)
        try source.replace(NSRange(location: 2, length: 5), with: "Four")
        autosave.submit(.init("Fourth step", source: source)) { _ in }
        guard let moved = autosave.flush()?.error as? TextAutosave.Conflict else {
            return fail("retargeted link was not treated as a conflict")
        }
        check(!moved.mayOverwrite, "do not overwrite a link that was retargeted")
        checkEqual(try Data(contentsOf: other), try Data(contentsOf: file))
    }
}
