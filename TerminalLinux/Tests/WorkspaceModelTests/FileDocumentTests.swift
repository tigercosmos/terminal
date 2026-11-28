//
//  FileDocumentTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import TestScratch
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// Reading, saving and noticing outside changes, on files in a fresh
/// temporary directory per test. The directories are left behind rather
/// than deleted: they are small, and nothing here removes files recursively.
struct FileDocumentTests {
    let directory: URL

    /// `files` in a `ScratchDirectory`, beside its marker, so the listings
    /// below see only what a test wrote.
    init() throws {
        directory = ScratchDirectory.make(prefix: "file-document").appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    private func file(_ name: String, _ bytes: [UInt8]) throws -> String {
        let url = directory.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url.path
    }

    private func file(_ name: String, _ text: String) throws -> String {
        try file(name, Array(text.utf8))
    }

    private func bytes(_ path: String) throws -> [UInt8] {
        [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
    }

    private func loaded(_ path: String) async -> FileDocument {
        let document = FileDocument(path: path)
        await document.loadIfNeeded()?.value
        return document
    }

    /// Edits and saves, the way the editor does: new text, then a save.
    private func edit(_ document: FileDocument, to text: String) {
        document.setText(text)
        #expect(document.isDirty == (text != document.savedText))
    }

    // MARK: - Reading

    @Test func nothingIsReadUntilNeeded() async throws {
        let path = try file("a.txt", "hello\n")
        let document = FileDocument(path: path)
        #expect(document.content == .notLoaded)
        await document.loadIfNeeded()?.value
        #expect(document.content == .text)
        #expect(document.text == "hello\n")
        #expect(!document.isDirty)
        #expect(!document.isReadOnly)
    }

    @Test func binaryOversizedAndMissingFilesAreNotText() async throws {
        #expect(await loaded(try file("b.bin", [0x66, 0x00, 0x67])).content == .unavailable("Binary file"))
        #expect(await loaded(try file("latin1.txt", [0x63, 0x61, 0x66, 0xE9])).content == .unavailable("Binary file"))
        let big = directory.appendingPathComponent("big.log")
        _ = FileManager.default.createFile(atPath: big.path, contents: nil)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(FileDocument.maxTextBytes + 1))
        try handle.close()
        #expect(await loaded(big.path).content == .unavailable("File is too large to open"))
        #expect(await loaded(directory.appendingPathComponent("gone.txt").path).content == .unavailable("Could not read file"))
        #expect(await loaded(directory.path).content == .unavailable("Could not read file"))
    }

    @Test func imagesAreRecognizedByExtension() async throws {
        let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47]
        #expect(await loaded(try file("pic.PNG", png)).content == .image(Data(png)))
    }

    @Test func aRemoteFileWithoutAConnectionSaysWhereItIs() async {
        let tab = FileTab(path: "/etc/hosts", remoteHost: "build")
        await tab.document.loadIfNeeded()?.value
        guard case .unavailable(let message) = tab.document.content else {
            Issue.record("expected a placeholder")
            return
        }
        #expect(message.contains("build"))
        #expect(tab.isReadOnly)
        #expect(tab.remoteHost == "build")
    }

    @Test func longLinesAreMeasured() async throws {
        let line = String(repeating: "x", count: FileDocument.longLineThreshold + 1)
        #expect(await loaded(try file("min.js", "a\n" + line + "\nb")).hasLongLines)
        #expect(await loaded(try file("ok.js", "a\nb\n")).hasLongLines == false)
    }

    // MARK: - Round trips

    @Test func utf8WithAndWithoutABOMRoundTrips() async throws {
        let plain = try file("plain.txt", "héllo\nwörld\n")
        let document = await loaded(plain)
        edit(document, to: "héllo\nwörld!\n")
        #expect(document.save())
        #expect(try bytes(plain) == Array("héllo\nwörld!\n".utf8))

        let withBOM = try file("bom.txt", [0xEF, 0xBB, 0xBF] + Array("one\n".utf8))
        let bomDocument = await loaded(withBOM)
        #expect(bomDocument.text == "one\n", "the mark is not part of the text")
        edit(bomDocument, to: "two\n")
        #expect(bomDocument.save())
        #expect(try bytes(withBOM) == [0xEF, 0xBB, 0xBF] + Array("two\n".utf8))
    }

    @Test func utf16RoundTripsInItsOwnByteOrder() async throws {
        let little = try file("le.txt", [0xFF, 0xFE, 0x61, 0x00, 0x0A, 0x00])
        let document = await loaded(little)
        #expect(document.text == "a\n")
        #expect(document.format.encoding == .utf16LittleEndian)
        edit(document, to: "é\n")
        #expect(document.save())
        #expect(try bytes(little) == [0xFF, 0xFE, 0xE9, 0x00, 0x0A, 0x00])

        let big = try file("be.txt", [0xFE, 0xFF, 0x00, 0x62])
        let bigDocument = await loaded(big)
        #expect(bigDocument.text == "b")
        edit(bigDocument, to: "bc")
        #expect(bigDocument.save())
        #expect(try bytes(big) == [0xFE, 0xFF, 0x00, 0x62, 0x00, 0x63])
    }

    @Test func crlfFilesEditAsLFAndSaveAsCRLF() async throws {
        let path = try file("dos.txt", "one\r\ntwo\r\n")
        let document = await loaded(path)
        #expect(document.text == "one\ntwo\n")
        #expect(document.format.usesCRLF)
        edit(document, to: "one\ntwo\nthree\n")
        #expect(document.save())
        #expect(try bytes(path) == Array("one\r\ntwo\r\nthree\r\n".utf8))
    }

    @Test func mixedLineBreaksAreKeptByteForByte() async throws {
        let path = try file("mixed.txt", "a\r\nb\nc")
        let document = await loaded(path)
        #expect(document.text == "a\r\nb\nc")
        #expect(!document.format.usesCRLF)
        edit(document, to: "a\r\nb\nc!")
        #expect(document.save())
        #expect(try bytes(path) == Array("a\r\nb\nc!".utf8))
    }

    @Test func noTrailingNewlineIsAdded() async throws {
        let path = try file("bare.txt", "last line")
        let document = await loaded(path)
        edit(document, to: "last line, edited")
        #expect(document.save())
        #expect(try bytes(path) == Array("last line, edited".utf8))
    }

    @Test func aSaveGoesThroughASymlinkAndKeepsIt() async throws {
        let real = try file("real.conf", "x = 1\n")
        let link = directory.appendingPathComponent("link.conf").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "real.conf")
        let document = await loaded(link)
        edit(document, to: "x = 2\n")
        #expect(document.save())
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == "real.conf")
        #expect(try bytes(real) == Array("x = 2\n".utf8))
    }

    @Test func aSaveKeepsPermissions() async throws {
        let path = try file("run.sh", "#!/bin/sh\n")
        chmod(path, 0o751)
        let document = await loaded(path)
        edit(document, to: "#!/bin/sh\necho hi\n")
        #expect(document.save())
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o751)
    }

    @Test func aSaveKeepsHardLinks() async throws {
        let path = try file("one.txt", "a\n")
        let other = directory.appendingPathComponent("two.txt").path
        #expect(link(path, other) == 0)
        let document = await loaded(path)
        edit(document, to: "b\n")
        // The first save of a file with other names asks first; the bar's
        // Overwrite answers (`ConfinementTests`).
        #expect(!document.save() && document.saveError == FileDocument.hardLinksMessage(2))
        #expect(try bytes(other) == Array("a\n".utf8), "nothing written before the answer")
        #expect(document.saveOverwritingChanges())
        #expect(try bytes(other) == Array("b\n".utf8), "written in place, not replaced")
    }

    @Test func aReadOnlyFileOpensReadOnly() async throws {
        let path = try file("locked.txt", "keep\n")
        chmod(path, 0o444)
        defer { chmod(path, 0o644) }
        // Root can write anything; the check is about this user's rights.
        guard geteuid() != 0 else { return }
        let document = await loaded(path)
        #expect(document.isReadOnly)
        #expect(document.content == .text)
    }

    @Test func aFailedSaveSaysWhy() async throws {
        let sub = directory.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
        let path = sub.appendingPathComponent("f.txt").path
        try "a".write(toFile: path, atomically: false, encoding: .utf8)
        let document = await loaded(path)
        edit(document, to: "b")
        chmod(path, 0o444)
        chmod(sub.path, 0o555)
        defer {
            chmod(sub.path, 0o755)
            chmod(path, 0o644)
        }
        guard geteuid() != 0 else { return }
        #expect(!document.save())
        #expect(document.saveError != nil)
        #expect(document.isDirty)
    }

    // MARK: - Dirty tracking

    @Test func undoingBackToTheSavedTextIsClean() async throws {
        let document = await loaded(try file("u.txt", "abc"))
        document.setText("abcd")
        #expect(document.isDirty)
        document.setText("abc")
        #expect(!document.isDirty, "back to the saved text")
        // A length that differs is dirty without the text being compared.
        var copies = 0
        document.liveText = {
            copies += 1
            return "abcd"
        }
        document.refreshDirtyState(characterCount: 4)
        #expect(document.isDirty)
        #expect(copies == 0)
        document.liveText = { "abc" }
        document.refreshDirtyState(characterCount: 3)
        #expect(!document.isDirty)
    }

    @Test func theTabMirrorsTheDocumentsDirtyState() async throws {
        let tab = FileTab(path: try file("m.txt", "1"))
        await tab.document.loadIfNeeded()?.value
        tab.document.setText("2")
        #expect(tab.isDirty)
        tab.document.setText("1")
        #expect(!tab.isDirty)
    }

    // MARK: - Outside changes

    @Test func aSaveOverAnOutsideChangeIsRefusedUntilOverwrite() async throws {
        let path = try file("c.txt", "mine\n")
        let document = await loaded(path)
        edit(document, to: "mine, edited\n")
        try "theirs\n".write(toFile: path, atomically: true, encoding: .utf8)
        #expect(!document.save())
        #expect(document.saveConflict)
        #expect(try bytes(path) == Array("theirs\n".utf8))
        #expect(document.saveOverwritingChanges())
        #expect(!document.saveConflict)
        #expect(try bytes(path) == Array("mine, edited\n".utf8))
    }

    @Test func aDirtyDocumentNoticesAnOutsideChangeAndCanKeepItsEdits() async throws {
        let path = try file("k.txt", "v1\n")
        let document = await loaded(path)
        edit(document, to: "v1 edited\n")
        #expect(document.reloadFromDiskIfClean() == nil, "a dirty document is only checked")
        #expect(!document.changedOnDisk)
        try "v2\n".write(toFile: path, atomically: true, encoding: .utf8)
        document.reloadFromDiskIfClean()
        #expect(document.changedOnDisk)
        #expect(document.text == "v1 edited\n")

        document.keepChanges()
        #expect(!document.changedOnDisk)
        document.reloadFromDiskIfClean()
        #expect(!document.changedOnDisk, "the kept change is not reported again")
        #expect(document.save(), "a change already seen does not stop the save")
        #expect(try bytes(path) == Array("v1 edited\n".utf8))
    }

    @Test func reloadTakesTheDisksVersion() async throws {
        let path = try file("r.txt", "v1\n")
        let document = await loaded(path)
        edit(document, to: "edits\n")
        try "v2\n".write(toFile: path, atomically: true, encoding: .utf8)
        let revision = document.reloadRevision
        document.discardChangesAndReload()
        await document.reloadFromDiskIfClean()?.value
        #expect(document.text == "v2\n")
        #expect(!document.isDirty)
        #expect(document.reloadRevision > revision)
    }

    @Test func aCleanDocumentFollowsTheDiskAndSkipsAnUnchangedOne() async throws {
        let path = try file("f.txt", "v1\n")
        let document = await loaded(path)
        let revision = document.reloadRevision
        await document.reloadFromDiskIfClean()?.value
        #expect(document.reloadRevision == revision, "same bytes: the editor is left alone")
        try "v2\n".write(toFile: path, atomically: true, encoding: .utf8)
        await document.reloadFromDiskIfClean()?.value
        #expect(document.text == "v2\n")
        #expect(document.reloadRevision == revision + 1)
    }

    @Test func anEditWinsOverAReadInFlight() async throws {
        let path = try file("e.txt", "v1\n")
        let document = await loaded(path)
        try "v2\n".write(toFile: path, atomically: true, encoding: .utf8)
        let read = document.reloadFromDiskIfClean()
        document.setText("typed\n")
        await read?.value
        #expect(document.text == "typed\n")
        #expect(document.isDirty)
    }

    // MARK: - Renames

    @Test func aRenameIsFollowedWithoutAConflict() async throws {
        let path = try file("old.txt", "a\n")
        let tab = FileTab(path: path)
        await tab.document.loadIfNeeded()?.value
        tab.document.setText("b\n")
        let moved = directory.appendingPathComponent("new.txt").path
        #expect(rename(path, moved) == 0)
        tab.updatePath(moved)
        #expect(tab.path == moved)
        #expect(tab.document.path == moved)
        #expect(tab.document.save(), "the rename is not an outside write")
        #expect(try bytes(moved) == Array("b\n".utf8))
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func aWorkspaceRenameReachesTheDocument() throws {
        let (workspace, _) = makeWorkspace()
        let path = try file("w.txt", "w")
        let file = try #require(workspace.openFile(path))
        let moved = directory.appendingPathComponent("w2.txt").path
        workspace.fileRenamed(from: path, to: moved)
        #expect(file.document.path == moved)
    }

    // MARK: - Offsets

    @Test func utf16OffsetsConvertToCharacterOffsets() {
        // "a😀b": the emoji is two UTF-16 units and one character.
        #expect(FileDocument.characterOffset(forUTF16Offset: 3, in: "a😀b", usesCRLF: false) == 2)
        #expect(FileDocument.characterOffset(forUTF16Offset: 2, in: "a😀b", usesCRLF: false) == 1, "inside the pair")
        #expect(FileDocument.characterOffset(forUTF16Offset: 99, in: "a😀b", usesCRLF: false) == 3, "clamped")
        // On disk "a\r\nb": macOS's offset 3 is before "b".
        #expect(FileDocument.characterOffset(forUTF16Offset: 3, in: "a\nb", usesCRLF: true) == 2)
        #expect(FileDocument.utf16Length(of: "a😀\n", usesCRLF: true) == 5)
        #expect(FileDocument.utf16Length(of: "a😀\n", usesCRLF: false) == 4)
    }

    // MARK: - Special files

    @Test func aFIFOOrADeviceIsRefusedWithoutBlocking() async throws {
        let fifo = directory.appendingPathComponent("pipe.txt").path
        #expect(mkfifo(fifo, 0o600) == 0)
        // No writer: a blocking open or read would never return.
        #expect(await loaded(fifo).content == .unavailable("Could not read file"))
        let device = directory.appendingPathComponent("null.txt").path
        try FileManager.default.createSymbolicLink(atPath: device, withDestinationPath: "/dev/null")
        #expect(await loaded(device).content == .unavailable("Could not read file"), "a device is not a text file")
    }

    @Test func theFirstReadIsOffTheMainActorAndReachesTheView() async throws {
        let path = try file("late.txt", "late\n")
        let document = FileDocument(path: path)
        var replaced = 0
        document.onTextReplaced = { replaced += 1 }
        let read = document.loadIfNeeded()
        #expect(document.content == .notLoaded, "the read is out, not done")
        #expect(document.loadIfNeeded() == read, "one read at a time")
        await read?.value
        #expect(document.text == "late\n")
        #expect(replaced == 1, "a view made before the read hears of it")
    }

    // MARK: - Dirty at once

    @Test func anEditMarksTheDocumentDirtyBeforeItsComparison() async throws {
        let path = try file("d.txt", "v1\n")
        let document = await loaded(path)
        let tab = FileTab(document: document)
        document.liveText = { "v1 typed\n" }
        document.noteEdited()
        #expect(document.isDirty && tab.isDirty, "dirty with the keystroke")
        // A read already out must not land on the edit.
        try "v2\n".write(toFile: path, atomically: true, encoding: .utf8)
        document.liveText = nil
        document.setText("v1\n")
        let read = document.reloadFromDiskIfClean()
        document.liveText = { "v1 typed\n" }
        document.noteEdited()
        await read?.value
        #expect(document.text == "v1 typed\n")
        #expect(document.savedText == "v1\n", "the read was dropped")
        // The comparison clears a mark the edit did not earn.
        document.liveText = { "v1\n" }
        document.refreshDirtyState()
        #expect(!document.isDirty)
    }

    // MARK: - Deletion

    @Test func aDeletedFileIsAnOutsideChangeAndASaveAsks() async throws {
        let path = try file("gone.txt", "v1\n")
        let document = await loaded(path)
        edit(document, to: "v1 edited\n")
        #expect(unlink(path) == 0)
        document.reloadFromDiskIfClean()
        #expect(document.changedOnDisk && document.isDeletedOnDisk)
        #expect(!document.save(), "the save asks rather than recreating it")
        #expect(document.saveConflict && document.isDeletedOnDisk)
        #expect(!FileManager.default.fileExists(atPath: path))
        document.keepChanges()
        document.reloadFromDiskIfClean()
        #expect(!document.changedOnDisk, "kept over: not reported again")
        #expect(document.save(), "kept over: the save recreates it")
        #expect(try bytes(path) == Array("v1 edited\n".utf8))
    }

    @Test func overwriteRecreatesADeletedFile() async throws {
        let path = try file("again.txt", "a\n")
        let document = await loaded(path)
        edit(document, to: "b\n")
        #expect(unlink(path) == 0)
        #expect(!document.save())
        #expect(document.saveOverwritingChanges())
        #expect(try bytes(path) == Array("b\n".utf8))
    }

    // MARK: - The fingerprint

    @Test func anEqualLengthWriteWithItsTimeRestoredIsStillAChange() async throws {
        let path = try file("same.txt", "aaaa\n")
        var before = stat()
        #expect(stat(path, &before) == 0)
        let document = await loaded(path)
        edit(document, to: "mine\n")
        // In place, same length, then the old modification time put back:
        // only the change time still tells.
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.write(contentsOf: Data("bbbb\n".utf8))
        try handle.close()
        var times = [before.st_atim, before.st_mtim]
        #expect(utimensat(AT_FDCWD, path, &times, 0) == 0)
        #expect(!document.save(), "the other write is not saved over")
        #expect(document.saveConflict)
        #expect(try bytes(path) == Array("bbbb\n".utf8))
    }

    @Test func aChangeOfModeAloneIsNotAChange() async throws {
        let path = try file("mode.sh", "x\n")
        let document = await loaded(path)
        edit(document, to: "y\n")
        chmod(path, 0o755)
        document.reloadFromDiskIfClean()
        #expect(!document.changedOnDisk, "same bytes: only the change time moved")
        #expect(document.save())
        #expect(try bytes(path) == Array("y\n".utf8))
    }

    @Test func aRenameThatCopiedTheFileIsNotAnOutsideChange() async throws {
        let path = try file("from.txt", "same\n")
        let tab = FileTab(path: path)
        await tab.document.loadIfNeeded()?.value
        tab.document.setText("edited\n")
        // What a move across file systems leaves: the same bytes in a new
        // inode, with a new modification time.
        let moved = directory.appendingPathComponent("to.txt").path
        try Data("same\n".utf8).write(to: URL(fileURLWithPath: moved))
        var times = [timespec(tv_sec: 1_000_000, tv_nsec: 0), timespec(tv_sec: 1_000_000, tv_nsec: 0)]
        #expect(utimensat(AT_FDCWD, moved, &times, 0) == 0)
        #expect(unlink(path) == 0)
        tab.updatePath(moved)
        #expect(tab.document.save(), "the bytes are the ones read: no conflict")
        #expect(try bytes(moved) == Array("edited\n".utf8))
    }

    // MARK: - Writing safely

    @Test func aFailedRenameClosesTheTemporaryFileOnce() async throws {
        let path = try file("once.txt", "a\n")
        let document = await loaded(path)
        edit(document, to: "b\n")
        let witness = Witness()
        let other = try file("witness.txt", "w")
        FileWriter.injectFailure(.rename, code: EXDEV, at: path) {
            // The lowest free number: the temporary file's, just closed.
            witness.descriptor = open(other, O_RDONLY | O_CLOEXEC)
        }
        #expect(!document.save())
        #expect(witness.descriptor >= 0)
        #expect(fcntl(witness.descriptor, F_GETFD) != -1, "a descriptor handed out after the close is still open")
        close(witness.descriptor)
        #expect(try bytes(path) == Array("a\n".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == ["once.txt", "witness.txt"])
    }

    @Test func anInPlaceSaveThatFailsPartWayPutsTheOldBytesBack() async throws {
        let original = [UInt8](repeating: 0x61, count: 100_000) + [0x0A]
        let path = try file("linked.txt", original)
        let other = directory.appendingPathComponent("link.txt").path
        #expect(link(path, other) == 0)
        let document = await loaded(path)
        edit(document, to: String(repeating: "b", count: 150_000) + "\n")
        // Asked about the other name first, and answered.
        #expect(!document.save() && document.saveError == FileDocument.hardLinksMessage(2))
        // Full disk after the first chunk is on: the file is part new.
        FileWriter.injectFailure(.overwrite(after: 65_536), code: ENOSPC, at: path)
        #expect(!document.saveOverwritingChanges())
        #expect(document.saveError != nil)
        #expect(document.isDirty)
        #expect(try bytes(path) == original, "the old bytes are back")
        #expect(try bytes(other) == original, "for every link")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == ["link.txt", "linked.txt"],
                "no copy is left once the old bytes are back")
    }

    @Test func aSaveKeepsTheGroupAndExtendedAttributes() async throws {
        let path = try file("meta.txt", "a\n")
        var groups = [gid_t](repeating: 0, count: 64)
        let count = getgroups(Int32(groups.count), &groups)
        let other = groups.prefix(Int(max(0, count))).first { $0 != getegid() }
        if let other { #expect(chown(path, uid_t.max, other) == 0) }
        let descriptor = open(path, O_RDONLY)
        let tagged = ExtendedAttributes.set("user.terminal-test", Array("kept".utf8), on: descriptor)
        close(descriptor)
        let document = await loaded(path)
        edit(document, to: "b\n")
        #expect(document.save())
        var info = stat()
        #expect(stat(path, &info) == 0)
        if let other { #expect(info.st_gid == other, "the group survives the replace") }
        if tagged {
            #expect(ExtendedAttributes.value(ofPath: path, name: "user.terminal-test") == Array("kept".utf8))
        }
        #expect(info.st_nlink == 1)
        #expect(try bytes(path) == Array("b\n".utf8))
    }

    // MARK: - Opening

    @Test func openingAnOpenFileRevealsItInsteadOfOpeningItTwice() throws {
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        let path = try file("o.txt", "o")
        let first = project.openFile(path)
        #expect(project.tabs.count == 2)
        #expect(project.tabs[1].focusedContent?.id == first.id, "after the selected tab")
        project.select(index: 0)
        let again = project.openFile(path)
        #expect(again === first)
        #expect(project.tabs.count == 2)
        #expect(project.selectedTab?.focusedContent?.id == first.id)
    }

    @Test func newFileTabsOpenBesideTheSelection() throws {
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        project.newSession()
        project.select(index: 0)
        let file = project.openFile(try file("n.txt", "n"))
        #expect(project.tabs.map(\.id).firstIndex(of: project.selectedTabID!) == 1)
        #expect(project.tabs[1].focusedContent?.id == file.id)
        #expect(project.tabs.count == 3)
    }

    @Test func openToTheSideSplitsOrFocuses() throws {
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        let path = try file("s.txt", "s")
        let file = project.openFileToSide(path)
        #expect(project.tabs.count == 1)
        #expect(project.selectedTab?.allPanes.count == 2)
        #expect(project.selectedTab?.focusedContent?.id == file.id)
        project.selectedTab?.focusPrevious()
        #expect(project.openFileToSide(path) === file)
        #expect(project.selectedTab?.allPanes.count == 2)
        #expect(project.selectedTab?.focusedContent?.id == file.id)
    }

    // MARK: - Snapshot

    @Test func editorStateRoundTripsThroughTheSnapshot() throws {
        let (workspace, _) = makeWorkspace()
        let path = try file("snap.txt", "snap")
        let file = try #require(workspace.openFile(path))
        let state = EditorState(selectionLocation: 7, selectionLength: 2, scrollX: 0, scrollY: 120.5)
        file.editorState = state
        let (snapshot, _) = workspace.makeSnapshot()
        let data = try SessionSnapshotFile.encode([snapshot])
        let restored = Workspace()
        #expect(restored.restore(from: try SessionSnapshotFile.decode(data)[0]))
        let files = restored.projects.flatMap(\.tabs).flatMap(\.allContents).compactMap { content -> FileTab? in
            if case .file(let file) = content { return file }
            return nil
        }
        #expect(files.map(\.path) == [path])
        #expect(files.first?.editorState == state)
        #expect(files.first?.document.content == .notLoaded, "restoring reads nothing")
    }
}

/// A descriptor a failure injection opened, read back by the test.
private final class Witness: @unchecked Sendable {
    var descriptor: Int32 = -1
}
