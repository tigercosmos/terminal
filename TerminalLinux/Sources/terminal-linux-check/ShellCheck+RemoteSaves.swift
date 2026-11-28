//
//  ShellCheck+RemoteSaves.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import CheckSupport
import Foundation
import GtkInterop
import ShellEditor
import ShellPanels
import TerminalCore
import WorkspaceModel

extension ShellCheck {
    /// What a save over ssh keeps when the host misbehaves under it, against
    /// the check's private server (`CheckSSHServer`), each through the
    /// editor as a user saves: an extended attribute on a file replaced by a
    /// rename, a path that turns into a directory just before that rename,
    /// and the connection dropping half-way through an in-place install —
    /// once with a hang-up, which the host's script answers by putting the
    /// old bytes back, and once killed outright, which leaves the old bytes
    /// under a name the next read finds and the editor's bar names.
    func remoteSaveGuarantees(server: CheckSSHServer, destination: RemoteShellDestination) async throws {
        let host = window.panelHost
        let directory = "\(server.home)/saves"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)

        // An attribute the old `cp -p` dropped.
        let attributed = "\(directory)/attrs.txt"
        try Data("attributes\n".utf8).write(to: URL(fileURLWithPath: attributed))
        try python("import os, sys; os.setxattr(sys.argv[1], 'user.note', b'important')", attributed)
        let attributedInode = inode(attributed)
        let (attributedTab, attributedEditor) = try await openRemote(attributed, on: destination, host: host, expecting: "attributes\n")
        try await editAndSave(attributedEditor, typing: "kept ")
        try await until("the attributed file saved", timeout: 10) {
            !attributedEditor.document.isDirty && !attributedEditor.document.isSaving
        }
        let note = try python("import os, sys; print(os.getxattr(sys.argv[1], 'user.note').decode())", attributed)
        expect(
            contents(attributed) == "kept attributes\n" && inode(attributed) != attributedInode
                && note.trimmingCharacters(in: .whitespacesAndNewlines) == "important",
            "a remote save replaces the file by a rename and keeps its extended attribute (\(note.debugDescription))"
        )

        // The path turns into a directory between the last look and the
        // rename: refused as a conflict, nothing put inside the directory.
        let swapped = "\(directory)/swap.txt"
        try Data("swap me\n".utf8).write(to: URL(fileURLWithPath: swapped))
        let (swapTab, swapEditor) = try await openRemote(swapped, on: destination, host: host, expecting: "swap me\n")
        try Data(swapped.utf8).write(to: URL(fileURLWithPath: "\(server.directory)/dir-next-save"))
        try await editAndSave(swapEditor, typing: "mine ")
        // The bar too: it follows the document on a later turn of the loop.
        try await until("the save onto a directory to be refused", timeout: 10) {
            swapEditor.document.saveConflict && !swapEditor.document.isSaving
                && swapEditor.barMessage == swapEditor.document.saveError
        }
        var info = stat()
        expect(
            stat(swapped, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
                && ((try? FileManager.default.contentsOfDirectory(atPath: swapped)) ?? ["?"]).isEmpty
                && contents("\(swapped).aside") == "swap me\n" && swapEditor.document.isDirty
                && swapEditor.barMessage == swapEditor.document.saveError,
            "a save onto a path that became a directory is a conflict, and nothing lands inside it (\(swapEditor.barMessage ?? ""))"
        )
        try await shoot("remote-save-onto-directory")

        // In place — a hard-linked file — and the connection drops half-way
        // through the install, with a hang-up: the old bytes go back.
        let linked = "\(directory)/linked.txt"
        let original = "the old bytes, every one of them\n"
        try Data(original.utf8).write(to: URL(fileURLWithPath: linked))
        link(linked, "\(directory)/linked-2.txt")
        let backup = "\(directory)/.linked.txt.terminal-backup"
        let (linkedTab, linkedEditor) = try await openRemote(linked, on: destination, host: host, expecting: original)
        try Data("HUP \(linked)".utf8).write(to: URL(fileURLWithPath: "\(server.directory)/cut-next-install"))
        try await editAndSave(linkedEditor, typing: "lost ")
        try await until("the hung-up install to fail", timeout: 15) {
            !linkedEditor.document.isSaving && linkedEditor.document.saveError != nil
        }
        expect(
            contents(linked) == original && contents("\(directory)/linked-2.txt") == original
                && !FileManager.default.fileExists(atPath: backup) && linkedEditor.document.isDirty
                && FileManager.default.fileExists(atPath: "\(server.directory)/cut-next-install.used"),
            "a hang-up during an in-place install puts the old bytes back, through every link, and keeps the edit (\(linkedEditor.barMessage ?? ""))"
        )

        // Killed outright: no trap runs. The old bytes stay at the name
        // derived from the file's, and the next read says where.
        try Data("KILL \(linked)".utf8).write(to: URL(fileURLWithPath: "\(server.directory)/cut-next-install"))
        try await editAndSave(linkedEditor, typing: "again ")
        // Its client waits for the lock the killed script still holds
        // (`RemoteDocumentIO.settleTimeout`) before it says so.
        try await until("the killed install to fail", timeout: 15 + RemoteDocumentIO.settleTimeout) {
            !linkedEditor.document.isSaving && linkedEditor.document.saveError != nil
                && FileManager.default.fileExists(atPath: backup)
        }
        expect(contents(backup) == original, "a killed in-place install leaves the old bytes beside the file, under a derived name")
        linkedEditor.document.discardChangesAndReload()
        try await until("the next read to name the backup", timeout: 10) {
            linkedEditor.document.remoteLeftoverBackup == backup
                && linkedEditor.barMessage == FileDocument.leftoverBackupMessage(backup)
        }
        expect(true, "and the next read of the file names that copy in the editor's bar")
        try await shoot("remote-leftover-backup")
        // The killed save never let go of its lock either: the next save
        // says so, naming it, and leaves it — only the user can tell it from
        // a save still running.
        try await editAndSave(linkedEditor, typing: "refused ")
        let locks = "\(server.directory)/tmp"
        try await until("the save behind a killed one's lock to be refused", timeout: 10) {
            !linkedEditor.document.isSaving && linkedEditor.document.saveError?.contains("\(locks)/terminal-lock.") == true
        }
        let lock = ((try? FileManager.default.contentsOfDirectory(atPath: locks)) ?? [])
            .filter { $0.hasPrefix("terminal-lock.") }
        expect(
            lock.count == 1 && contents(backup) == original,
            "a lock a killed save left refuses the next save, named in the bar, and is left alone (\(linkedEditor.barMessage ?? ""))"
        )
        try await shoot("remote-save-busy")
        // The user removes it (an empty directory, by its own name).
        for name in lock { rmdir("\(locks)/\(name)") }
        try await editAndSave(linkedEditor, typing: "again ")
        try await until("the save over a leftover backup to be refused", timeout: 10) {
            !linkedEditor.document.isSaving && linkedEditor.document.saveError?.contains(backup) == true
        }
        expect(
            contents(backup) == original && FileManager.default.fileExists(atPath: backup),
            "an in-place save refuses to go on while that copy is there, and never removes it (\(linkedEditor.barMessage ?? ""))"
        )
        // Closed again, so the steps after these see no request of theirs
        // on the connection — a reload, an outside-change check.
        for (tab, editor) in [(attributedTab, attributedEditor), (swapTab, swapEditor), (linkedTab, linkedEditor)] {
            if editor.document.isDirty { editor.document.discardChangesAndReload() }
            workspace.selectedProject?.closeContent(.file(tab))
        }
    }

    /// What another program — or another save — does to a file while it is
    /// saved over ssh: two saves of one file at once, a file replaced by a
    /// link to another that holds the same bytes, and a hang-up in the
    /// moment after an in-place write was proved whole.
    func remoteSaveRaces(server: CheckSSHServer, destination: RemoteShellDestination) async throws {
        let host = window.panelHost
        let directory = "\(server.home)/saves"
        let locks = "\(server.directory)/tmp"
        func heldLocks() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: locks)) ?? []).filter { $0.hasPrefix("terminal-lock.") }
        }

        // Two saves of one file at once: the editor's install held half-way
        // — as a slow one, or one whose client gave up, still running — and
        // another document's save of the same file meanwhile. The second is
        // refused before it touches anything; the first then finishes, and
        // no trap of either puts old bytes back over the other's work.
        let overlap = "\(directory)/overlap.txt"
        try Data("overlap\n".utf8).write(to: URL(fileURLWithPath: overlap))
        link(overlap, "\(directory)/overlap-2.txt") // in place
        let (overlapTab, overlapEditor) = try await openRemote(overlap, on: destination, host: host, expecting: "overlap\n")
        try Data(overlap.utf8).write(to: URL(fileURLWithPath: "\(server.directory)/hold-next-install"))
        try await editAndSave(overlapEditor, typing: "first ")
        try await until("the first save to be installing", timeout: 15) {
            FileManager.default.fileExists(atPath: "\(overlap).held")
        }
        let second = FileDocument(path: overlap, location: .remote(destination))
        second.loadIfNeeded()
        // Whatever the file holds half-way through the first install: the
        // second save is refused before its checksum is looked at.
        try await until("the second document's text", timeout: 10) { second.content == .text }
        second.setText("second overlap\n")
        let secondSaved = await second.saveAndWait()
        let secondError = second.saveError ?? ""
        _ = FileManager.default.createFile(atPath: "\(overlap).go", contents: nil)
        try await until("the first save to finish", timeout: 15) {
            !overlapEditor.document.isSaving && !overlapEditor.document.isDirty
        }
        expect(
            !secondSaved && secondError.contains("\(locks)/terminal-lock.")
                && contents(overlap) == "first overlap\n" && contents("\(directory)/overlap-2.txt") == "first overlap\n"
                && !FileManager.default.fileExists(atPath: "\(directory)/.overlap.txt.terminal-backup") && heldLocks().isEmpty,
            "two saves of one remote file at once: the second is refused for the first's lock, and the first lands whole (\(secondError))"
        )

        // The file replaced by a link to another file holding the very same
        // bytes: the checksum would pass, but the path is not what was read.
        let replaced = "\(directory)/replaced.txt", other = "\(directory)/other.txt"
        try Data("same bytes\n".utf8).write(to: URL(fileURLWithPath: replaced))
        let (replacedTab, replacedEditor) = try await openRemote(replaced, on: destination, host: host, expecting: "same bytes\n")
        try Data("same bytes\n".utf8).write(to: URL(fileURLWithPath: other))
        symlink(other, "\(replaced).link")
        rename("\(replaced).link", replaced)
        try await editAndSave(replacedEditor, typing: "mine ")
        try await until("the save onto a link to be refused", timeout: 10) {
            replacedEditor.document.saveConflict && !replacedEditor.document.isSaving
                && replacedEditor.barMessage == replacedEditor.document.saveError
        }
        var info = stat()
        expect(
            contents(other) == "same bytes\n" && lstat(replaced, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
                && replacedEditor.document.saveError == FileDocument.remoteReplacedMessage
                && replacedEditor.barMessage == FileDocument.remoteReplacedMessage && replacedEditor.document.isDirty,
            "a remote file replaced by a link to another with the same bytes is refused, and the other file kept (\(replacedEditor.barMessage ?? ""))"
        )
        try await shoot("remote-save-replaced-by-link")

        // A hang-up just after the in-place write was proved whole: the save
        // was complete, and it stays saved.
        let hung = "\(directory)/hung.txt"
        try Data("before the hang-up\n".utf8).write(to: URL(fileURLWithPath: hung))
        link(hung, "\(directory)/hung-2.txt") // in place
        let (hungTab, hungEditor) = try await openRemote(hung, on: destination, host: host, expecting: "before the hang-up\n")
        try Data(hung.utf8).write(to: URL(fileURLWithPath: "\(server.directory)/hup-after-write"))
        try await editAndSave(hungEditor, typing: "kept ")
        // Ctrl+S, or — should the key land before the editor has the
        // edit — the editor's own Save, which is what the key runs.
        let used = "\(server.directory)/hup-after-write.used"
        let started: ()? = try? await until("the save to start", timeout: 3) {
            FileManager.default.fileExists(atPath: used)
        }
        if started == nil, !hungEditor.document.isSaving { _ = hungEditor.save() }
        try await until("the save hung up on after its write", timeout: 15) {
            FileManager.default.fileExists(atPath: used) && !hungEditor.document.isSaving
        }
        expect(
            FileManager.default.fileExists(atPath: "\(hung).hung") && !hungEditor.document.isDirty
                && hungEditor.document.saveError == nil && contents(hung) == "kept before the hang-up\n"
                && contents("\(directory)/hung-2.txt") == "kept before the hang-up\n"
                && !FileManager.default.fileExists(atPath: "\(directory)/.hung.txt.terminal-backup") && heldLocks().isEmpty,
            "a hang-up just after a whole in-place write keeps the save (\(hungEditor.barMessage ?? ""); dirty \(hungEditor.document.isDirty), \(contents(hung)?.debugDescription ?? "nothing"))"
        )

        for (tab, editor) in [(overlapTab, overlapEditor), (replacedTab, replacedEditor), (hungTab, hungEditor)] {
            if editor.document.isDirty { editor.document.discardChangesAndReload() }
            workspace.selectedProject?.closeContent(.file(tab))
        }
    }

    /// Opens `path` on `destination` from the panels, as a click in the
    /// Files panel does, and waits for its text.
    private func openRemote(
        _ path: String, on destination: RemoteShellDestination, host: PanelHost, expecting text: String
    ) async throws -> (FileTab, FileSurface) {
        host.services.openFile(.remote(path: path, destination: destination))
        let file = try await untilContent("the tab of \(path)") { content -> FileTab? in
            if case .file(let file) = content, file.path == path { return file }
            return nil
        }
        let editor = try unwrap(fileSurface(file), "the editor of \(path)")
        try await until("the text of \(path)", timeout: 10) { editor.page == .text && editor.buffer.text == text }
        return (file, editor)
    }

    /// Types `text` at the start of the file and presses Ctrl+S.
    private func editAndSave(_ editor: FileSurface, typing text: String) async throws {
        let input = try unwrap(input, "the injector")
        try await placeAndFocusWindow()
        editor.focus()
        try await until("the editor to take the keyboard") { [self] in focusedWidget() == editor.sourceView }
        input.tap(Keysym.home, holding: [Keysym.controlL])
        input.type(text)
        try await until("the edit") { editor.document.isDirty }
        input.tap(UInt(Character("s").asciiValue!), holding: [Keysym.controlL])
    }

    private func contents(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    private func inode(_ path: String) -> UInt64 {
        var info = stat()
        return stat(path, &info) == 0 ? UInt64(info.st_ino) : 0
    }

    /// stdout of `python3 -c source path`: the check's way to the extended
    /// attribute calls, which Swift's Glibc module does not declare.
    @discardableResult
    private func python(_ source: String, _ path: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-c", source, path]
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.runWithDefaultSignals()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CheckFailure("python3 failed on \(path)") }
        return String(decoding: data, as: UTF8.self)
    }
}
