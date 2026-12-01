import Darwin
import Foundation
import SkyDocs
import SkyMarkdown
import SkySheetCore
import SkySheetFiles

/// 工作区存储、项目路径边界防御与新建空白文件自检。
@MainActor
func workspaceChecks() {
    func expectError(_ expected: WorkspaceError, _ label: String, _ body: () throws -> Void) {
        do {
            try body()
            fail("\(label): expected \(expected), succeeded instead")
        } catch let error as WorkspaceError {
            checkEqual(error, expected, label)
        } catch {
            fail("\(label): expected \(expected), got \(error)")
        }
    }

    group("workspace: projects, recents, storage and boundaries") {
        let temp = try makeTemporaryDirectory()
        let catalogURL = temp.appendingPathComponent("workspace.json")
        let localRoot = temp.appendingPathComponent("LocalSkyFolio", isDirectory: true)
        let icloudRoot = temp.appendingPathComponent("iCloudSkyFolio", isDirectory: true)
        let store = WorkspaceStore(catalogURL: catalogURL, localRootURL: localRoot, iCloudRootURL: .some(icloudRoot))

        check(store.isICloudAvailable, "iCloud root configured")
        checkEqual(store.snapshot.defaultStorage, .iCloud, "defaults to iCloud when available")
        checkEqual(store.snapshot.mcpAccessLevel, .l2, "MCP access defaults to L2")

        let homeProj = try store.createProjectFolder(name: "Home 2026", storage: .iCloud)
        checkEqual(homeProj.storage, .iCloud, "project created in iCloud")
        check(FileManager.default.fileExists(atPath: homeProj.url.path), "project folder exists on disk")

        let localProj = try store.createProjectFolder(name: "Local Notes", storage: .local)
        checkEqual(localProj.storage, .local, "project created locally")

        // 兄弟目录同前缀碰撞不能被当成项目内路径（/tmp/Home 2026 vs /tmp/Home 20262）。
        let sibling = icloudRoot.appendingPathComponent("Home 20262/secret.xlsx")
        check(!store.isURL(sibling, inside: homeProj), "sibling prefix is outside project")

        // 逃逸软链和悬空软链都必须被拒绝。
        let outsideFile = temp.appendingPathComponent("outside.md")
        try Data("# outside".utf8).write(to: outsideFile)
        let escapingLink = homeProj.url.appendingPathComponent("escape.md")
        try FileManager.default.createSymbolicLink(at: escapingLink, withDestinationURL: outsideFile)
        let danglingLink = homeProj.url.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(at: danglingLink, withDestinationURL: temp.appendingPathComponent("nowhere"))

        check(!store.isURL(escapingLink, inside: homeProj), "escaping symlink is outside project")
        check(!store.isURL(danglingLink, inside: homeProj), "dangling symlink is outside project")
        check(!store.isURL(danglingLink.appendingPathComponent("nested.md"), inside: homeProj),
              "child of dangling symlink is outside project")
        #if os(macOS)
        checkEqual(WorkspaceStore.defaultLocalRootURL().deletingLastPathComponent().standardizedFileURL.path,
                   URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path,
                   "macOS local root avoids iCloud-synced Documents folder")
        #endif
        expectError(.outsideProject, "resolveSafeSubpath blocks ..") {
            _ = try store.resolveSafeSubpath("../outside.md", inside: homeProj)
        }
        expectError(.outsideProject, "resolveSafeSubpath blocks dangling symlink") {
            _ = try store.resolveSafeSubpath("dangling/nested", inside: homeProj)
        }
        expectError(.outsideProject, "resolveSafeSubpath blocks escaping symlink") {
            _ = try store.resolveSafeSubpath("escape.md", inside: homeProj)
        }

        // 正常子目录与新建空白文件（.xlsx + .md），且绝不覆盖已有文件。
        let sub = homeProj.url.appendingPathComponent("Contracts", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let sheetURL = try BlankFileCreator.create(kind: .xlsx, named: "Loan Plan", in: homeProj.url)
        checkEqual(sheetURL.lastPathComponent, "Loan Plan.xlsx", "auto appends .xlsx extension")
        let loadedXLSX = try XLSXReader.read(Data(contentsOf: sheetURL))
        checkEqual(loadedXLSX.sheets.count, 1, "blank xlsx has one sheet")
        checkEqual(loadedXLSX.sheets[0].name, "Sheet1", "blank xlsx sheet name")

        expectError(.alreadyExists(sheetURL.path), "BlankFileCreator refuses overwrite") {
            _ = try BlankFileCreator.create(kind: .xlsx, named: "Loan Plan.xlsx", in: homeProj.url)
        }
        let uniqueURL = try BlankFileCreator.createUnique(kind: .xlsx, baseName: "Loan Plan", in: homeProj.url)
        checkEqual(uniqueURL.lastPathComponent, "Loan Plan 2.xlsx", "createUnique appends numeric suffix")

        let mdURL = try BlankFileCreator.create(kind: .markdown, named: "Notes", in: sub, initialMarkdown: "# Inspection\n\nOK\n")
        checkEqual(mdURL.lastPathComponent, "Notes.md", "auto appends .md extension")
        let parsedMD = try MarkdownReader.read(Data(contentsOf: mdURL))
        checkEqual(parsedMD.model.title, "Inspection", "blank markdown parses cleanly")

        // 扫描项目：不显示逃逸软链、不显示指向目录的 .md 软链、不显示无关文件，能显示 .xlsx / .md / 子目录。
        try Data("ignored".utf8).write(to: homeProj.url.appendingPathComponent("noise.bin"))
        try Data("hidden".utf8).write(to: homeProj.url.appendingPathComponent(".secret.md"))
        let dirSymlinkAsMD = homeProj.url.appendingPathComponent("DirAsFile.md")
        try FileManager.default.createSymbolicLink(at: dirSymlinkAsMD, withDestinationURL: sub)
        let topEntries = try store.listEntries(in: homeProj, recursive: false)
        check(topEntries.contains { $0.isFolder && $0.name == "Contracts" }, "top-level lists subfolder")
        check(topEntries.contains { !$0.isFolder && $0.name == "Loan Plan.xlsx" }, "top-level lists xlsx")
        check(!topEntries.contains { $0.name == "escape.md" }, "escaping symlink filtered out")
        check(!topEntries.contains { $0.name == "DirAsFile.md" }, "symlink pointing to directory is not listed as file")
        check(!topEntries.contains { $0.name == "noise.bin" || $0.name == ".secret.md" }, "unsupported and hidden files filtered out")

        let recursiveEntries = try store.listEntries(in: homeProj, recursive: true)
        check(recursiveEntries.contains { $0.name == "Notes.md" && $0.folderLabel == "Home 2026 / Contracts" }, "recursive scan includes subfolder file")

        // 保留磁盘已有目录组件的首尾空格（" Reports" 不得被改成 "Reports"），并验证目录 fd 原子建文件。
        let spacedDir = homeProj.url.appendingPathComponent(" Reports", isDirectory: true)
        let plainDir = homeProj.url.appendingPathComponent("Reports", isDirectory: true)
        try FileManager.default.createDirectory(at: spacedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: plainDir, withIntermediateDirectories: true)
        let resolvedSpaced = try store.resolveSafeSubpath(" Reports", inside: homeProj)
        checkEqual(resolvedSpaced.lastPathComponent, " Reports", "resolveSafeSubpath preserves leading space on existing folder")
        let (spacedFD, spacedURL) = try store.openVerifiedDirectoryFD(in: homeProj, subfolder: " Reports")
        let fdCreated = try BlankFileCreator.create(kind: .markdown, named: "Draft.md", inDirectoryFD: spacedFD, directoryURL: spacedURL)
        close(spacedFD)
        check(FileManager.default.fileExists(atPath: spacedDir.appendingPathComponent("Draft.md").path),
              "fd-pinned create writes into exact spaced subfolder")
        check(!FileManager.default.fileExists(atPath: plainDir.appendingPathComponent("Draft.md").path),
              "fd-pinned create does not spill into trimmed sibling folder")
        checkEqual(fdCreated.deletingLastPathComponent().lastPathComponent, " Reports", "returned URL preserves spaced folder")

        // 后段子路径非法时，绝不能先在磁盘上建出前段缺失目录。
        expectError(.outsideProject, "openVerifiedDirectoryFD validates all parts before mkdirat") {
            let (fd, _) = try store.openVerifiedDirectoryFD(in: homeProj, subfolder: "NeverCreateMe/../bad",
                                                            createMissingSubfolders: true)
            close(fd)
        }
        check(!FileManager.default.fileExists(atPath: homeProj.url.appendingPathComponent("NeverCreateMe").path),
              "invalid trailing subpath leaves no partial directory on disk")

        // 最近打开、置顶、书签和持久化往返。
        let bookmark = WorkspaceStore.makeBookmark(for: sheetURL)
        check(bookmark != nil, "creates file bookmark")
        store.recordOpen(url: sheetURL, bookmark: bookmark)
        check(store.togglePin(url: sheetURL, bookmark: bookmark), "pinning returns true")
        try store.setDefaultStorage(.local)
        try store.setMCPAccessLevel(.l3)

        let reloaded = WorkspaceStore(catalogURL: catalogURL, localRootURL: localRoot, iCloudRootURL: .some(icloudRoot))
        checkEqual(reloaded.snapshot.projects.count, 2, "projects persisted")
        checkEqual(reloaded.snapshot.defaultStorage, .local, "default storage persisted")
        checkEqual(reloaded.snapshot.mcpAccessLevel, .l3, "MCP access level persisted")
        let pinnedEntry = reloaded.listRecents(pinnedOnly: true).first
        checkEqual(pinnedEntry?.name, "Loan Plan.xlsx", "pinned file persisted")
        check(pinnedEntry?.bookmark != nil, "bookmark persisted on recent item")
        if let savedBookmark = pinnedEntry?.bookmark {
            checkEqual(WorkspaceStore.resolveBookmark(savedBookmark)?.resolvingSymlinksInPath().standardizedFileURL.path,
                       sheetURL.resolvingSymlinksInPath().standardizedFileURL.path, "bookmark resolves to original file")
        }

        // 文件被改名或移动后，togglePin 应按文件身份更新原置顶记录，绝不产生重复条目。
        let movableBefore = homeProj.url.appendingPathComponent("MovablePin.md")
        let movableAfter = homeProj.url.appendingPathComponent("MovablePinRenamed.md")
        try Data("# move".utf8).write(to: movableBefore)
        let moveBookmark = WorkspaceStore.makeBookmark(for: movableBefore)
        check(reloaded.togglePin(url: movableBefore, bookmark: moveBookmark), "pins movable file")
        try FileManager.default.moveItem(at: movableBefore, to: movableAfter)
        check(!reloaded.togglePin(url: movableAfter, bookmark: moveBookmark), "unpins renamed file in place without duplicating")
        check(reloaded.listRecents(pinnedOnly: true).filter { $0.name.hasPrefix("MovablePin") }.isEmpty,
              "renamed unpinned file leaves zero duplicate pinned items")

        // 移出项目到独立目录并显式重新打开后，保留置顶标记但清除旧项目归属，继续出现在 Recent 与 Pinned 中。
        let movedOutBefore = homeProj.url.appendingPathComponent("MoveOutOfProject.md")
        let movedOutAfter = temp.appendingPathComponent("MoveOutOfProject.md")
        try Data("# moved out".utf8).write(to: movedOutBefore)
        reloaded.recordOpen(url: movedOutBefore)
        check(reloaded.togglePin(url: movedOutBefore), "pins file inside project before move")
        try FileManager.default.moveItem(at: movedOutBefore, to: movedOutAfter)
        reloaded.recordOpen(url: movedOutAfter)
        check(reloaded.listRecents(pinnedOnly: true).contains { $0.url.standardizedFileURL.path == movedOutAfter.standardizedFileURL.path },
              "file moved outside project and reopened stays pinned and visible in Pinned")
        check(reloaded.listRecents(pinnedOnly: false).contains { $0.url.standardizedFileURL.path == movedOutAfter.standardizedFileURL.path },
              "file moved outside project and reopened stays visible in Recent")

        // 超过最大深度上限时，scanEntries 和 scanAllKnownFiles 都必须明确报告 truncated = true。
        var deep = homeProj.url
        for level in 1...(WorkspaceStore.maxScanDepth + 2) {
            deep = deep.appendingPathComponent("L\(level)", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data("# deep".utf8).write(to: deep.appendingPathComponent("HiddenDeep.md"))
        let deepScan = try reloaded.scanEntries(in: homeProj, recursive: true)
        check(deepScan.truncated, "deep folder reports scanEntries truncated")
        check(reloaded.scanAllKnownFiles(includeDefaultFolders: false).truncated, "deep folder reports scanAllKnownFiles truncated")

        // 项目根目录被移走并掉包成软链或全新目录时，必须拒绝将授权转给替代目录；
        // 且原项目的最近/置顶记录绝不能被静默降级为独立文件放行。
        let projFileBeforeSwap = localProj.url.appendingPathComponent("Sensitive.md")
        try Data("# real".utf8).write(to: projFileBeforeSwap)
        reloaded.recordOpen(url: projFileBeforeSwap)
        check(reloaded.listRecents().contains { $0.name == "Sensitive.md" }, "project recent visible while root is valid")

        let decoyDir = temp.appendingPathComponent("DecoyOutside", isDirectory: true)
        try FileManager.default.createDirectory(at: decoyDir, withIntermediateDirectories: true)
        try Data("# decoy".utf8).write(to: decoyDir.appendingPathComponent("Secret.md"))
        let movedAway = temp.appendingPathComponent("MovedOriginal", isDirectory: true)
        try FileManager.default.moveItem(at: localProj.url, to: movedAway)
        try FileManager.default.createSymbolicLink(at: localProj.url, withDestinationURL: decoyDir)
        expectError(.projectRootChanged(localProj.name), "rejects project root replaced with symlink") {
            _ = try reloaded.verifyProjectRoot(localProj)
        }
        check(reloaded.registeredProjectCovering(localProj.url.appendingPathComponent("Secret.md"))?.id == localProj.id,
              "access through stale project path still maps to stale project")
        check(reloaded.registeredProjectCovering(decoyDir.appendingPathComponent("Secret.md")) == nil,
              "direct access to symlink target outside stale project is not misclassified as stale project")
        check(!reloaded.isURL(localProj.url.appendingPathComponent("Secret.md"), inside: localProj),
              "replaced symlink project root fails containment check")
        try FileManager.default.removeItem(at: localProj.url)
        try FileManager.default.createDirectory(at: localProj.url, withIntermediateDirectories: false)
        try Data("# spoofed".utf8).write(to: localProj.url.appendingPathComponent("Sensitive.md"))
        check(!reloaded.listRecents().contains { $0.name == "Sensitive.md" },
              "stale project recent is NOT downgraded to standalone file when project root changed")
        expectError(.projectRootChanged(localProj.name), "rejects project root replaced with new directory") {
            _ = try reloaded.verifyProjectRoot(localProj)
        }
        // 用户显式重新授权后，失效项目可恢复到新目录身份。
        let reauthorized = try reloaded.reauthorizeProject(id: localProj.id, url: localProj.url)
        _ = try reloaded.verifyProjectRoot(reauthorized)
        // 还原原目录并同步回原身份以便后续测试。
        try FileManager.default.removeItem(at: localProj.url)
        try FileManager.default.moveItem(at: movedAway, to: localProj.url)
        let restoredLocal = try reloaded.reauthorizeProject(id: localProj.id, url: localProj.url)

        // 无法读取的项目根目录必须报错（不能伪装为空项目）；无法读取的子目录必须标明 truncated = true。
        let lockedSub = restoredLocal.url.appendingPathComponent("LockedSub", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedSub, withIntermediateDirectories: true)
        try Data("# hidden".utf8).write(to: lockedSub.appendingPathComponent("Inside.md"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedSub.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedSub.path) }
        let partialScan = try reloaded.scanEntries(in: restoredLocal, recursive: true)
        check(partialScan.truncated, "unreadable subfolder marks scan truncated")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedSub.path)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: restoredLocal.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: restoredLocal.url.path) }
        var rootReadFailed = false
        do { _ = try reloaded.scanEntries(in: restoredLocal, recursive: true) } catch { rootReadFailed = true }
        check(rootReadFailed, "unreadable project root throws instead of returning empty list")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: restoredLocal.url.path)

        // 目录文件存在但不可读时，绝不用空工作区覆盖原配置；恢复权限后数据完好无损。
        let protectedCatalog = temp.appendingPathComponent("protected-workspace.json")
        let seeded = WorkspaceStore(catalogURL: protectedCatalog, localRootURL: localRoot, iCloudRootURL: .some(icloudRoot))
        _ = try seeded.createProjectFolder(name: "KeepMe", storage: .local)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: protectedCatalog.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: protectedCatalog.path) }
        let unreadableStore = WorkspaceStore(catalogURL: protectedCatalog, localRootURL: localRoot, iCloudRootURL: .some(icloudRoot))
        expectError(.catalogUnreadable(protectedCatalog.path), "refuses mutating unreadable workspace catalog") {
            try unreadableStore.setMCPAccessLevel(.l3)
        }
        unreadableStore.recordOpen(url: sheetURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: protectedCatalog.path)
        let verifiedAfterRestore = WorkspaceStore(catalogURL: protectedCatalog, localRootURL: localRoot, iCloudRootURL: .some(icloudRoot))
        checkEqual(verifiedAfterRestore.snapshot.projects.first?.name, "KeepMe", "unreadable catalog was never overwritten")

        // 嵌套子项目被同名新目录替换后，经父项目 openVerifiedDirectoryFD、递归扫描和 owningProject 都必须拒绝回退到父项目。
        let nestedChildDir = homeProj.url.appendingPathComponent("NestedChildProj", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedChildDir, withIntermediateDirectories: true)
        let nestedChild = try reloaded.linkProjectFolder(url: nestedChildDir, displayName: "NestedChild")
        let nestedMoved = temp.appendingPathComponent("NestedChildMoved", isDirectory: true)
        try FileManager.default.moveItem(at: nestedChildDir, to: nestedMoved)
        try FileManager.default.createDirectory(at: nestedChildDir, withIntermediateDirectories: false)
        try Data("# spoofed child".utf8).write(to: nestedChildDir.appendingPathComponent("SpoofedChild.md"))
        expectError(.projectRootChanged("NestedChild"), "openVerifiedDirectoryFD rejects swapped nested child project") {
            let (fd, _) = try reloaded.openVerifiedDirectoryFD(in: homeProj, subfolder: "NestedChildProj")
            close(fd)
        }
        let parentScanWithBadChild = try reloaded.scanEntries(in: homeProj, recursive: true)
        check(parentScanWithBadChild.truncated, "parent scan marks truncated when skipping swapped nested child project")
        check(!parentScanWithBadChild.entries.contains { $0.name == "SpoofedChild.md" },
              "parent scan does not surface files from swapped nested child project")
        check(reloaded.owningProject(for: nestedChildDir.appendingPathComponent("SpoofedChild.md")) == nil,
              "owningProject does not fall back to parent when nested child project root changed")
        try reloaded.removeProject(id: nestedChild.id)

        // 绝对路径查询项目时保留末尾空格，区分同父目录下的 "Notes" 与 "Notes "。
        let plainNotesDir = temp.appendingPathComponent("Notes", isDirectory: true)
        let spacedNotesDir = temp.appendingPathComponent("Notes ", isDirectory: true)
        try FileManager.default.createDirectory(at: plainNotesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: spacedNotesDir, withIntermediateDirectories: true)
        let plainNotesProj = try reloaded.linkProjectFolder(url: plainNotesDir, displayName: "Notes Plain")
        let spacedNotesProj = try reloaded.linkProjectFolder(url: spacedNotesDir, displayName: "Notes Trailing Space")
        checkEqual(try reloaded.resolveProject(spacedNotesProj.path).id, spacedNotesProj.id,
                   "resolveProject preserves trailing space in absolute path")
        try reloaded.removeProject(id: plainNotesProj.id)
        try reloaded.removeProject(id: spacedNotesProj.id)

        // 大小写不敏感卷上，已失效项目的大小写变体路径仍须命中失效项目，绝不能绕过根目录身份检查。
        if (try? temp.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) == false {
            let caseProj = try reloaded.createProjectFolder(name: "CaseGuard", storage: .local)
            let caseMoved = temp.appendingPathComponent("CaseGuardMoved", isDirectory: true)
            try FileManager.default.moveItem(at: caseProj.url, to: caseMoved)
            try FileManager.default.createDirectory(at: caseProj.url, withIntermediateDirectories: false)
            let differentCaseURL = caseProj.url.deletingLastPathComponent()
                .appendingPathComponent("caseguard/File.md")
            checkEqual(reloaded.registeredProjectCovering(differentCaseURL)?.id, caseProj.id,
                       "case-variant path still resolves to stale project on case-insensitive volume")
            try reloaded.removeProject(id: caseProj.id)
        }

        // iOS 容器 UUID 变化后，通过 relativeToLocalRoot 记录的本机项目仍能平滑解析到新容器路径并通过根目录身份核验。
        let containerCatalog = temp.appendingPathComponent("container-workspace.json")
        let containerA = temp.appendingPathComponent("ContainerA/Documents", isDirectory: true)
        let containerB = temp.appendingPathComponent("ContainerB/Documents", isDirectory: true)
        let storeA = WorkspaceStore(catalogURL: containerCatalog, localRootURL: containerA, iCloudRootURL: .some(nil))
        let portableProj = try storeA.createProjectFolder(name: "Portable Notes", storage: .local)
        checkEqual(portableProj.relativeToLocalRoot, "Portable Notes", "local project saves relativeToLocalRoot")
        try FileManager.default.createDirectory(at: containerB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: containerA, to: containerB)
        let storeB = WorkspaceStore(catalogURL: containerCatalog, localRootURL: containerB, iCloudRootURL: .some(nil))
        if let relocated = storeB.snapshot.projects.first {
            let resolved = try storeB.verifyProjectRoot(relocated)
            checkEqual(resolved.standardizedFileURL.path,
                       containerB.appendingPathComponent("Portable Notes").standardizedFileURL.path,
                       "relocated local project resolves under new container root")
        } else {
            fail("relocated project missing after container move")
        }

        // 重命名和移除登记不动硬盘文件夹。
        _ = try reloaded.renameProject(id: localProj.id, newName: "Personal Notes")
        checkEqual(try reloaded.resolveProject("Personal Notes").id, localProj.id, "renamed project resolves by new name")
        try reloaded.removeProject(id: localProj.id)
        check(FileManager.default.fileExists(atPath: localProj.url.path), "unlinking project keeps disk folder intact")
    }
}
