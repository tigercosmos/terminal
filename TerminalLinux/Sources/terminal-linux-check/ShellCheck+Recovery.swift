//
//  ShellCheck+Recovery.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import CGtk
import Foundation
import TerminalApp
import WorkspaceModel

extension ShellCheck {
    // MARK: - A quit by signal with unsaved edits

    /// A signal with a file edited and unsaved: nobody is there to ask, so
    /// the buffer is copied under the state directory — private, beside the
    /// file's own path — the file itself is left as it was on disk, and the
    /// next launch says where the copy is, once. The signal is SIGQUIT, a
    /// real one, through the app's own handling: by default it ends the
    /// process on the spot.
    func signalKeepsUnsavedEdits() async throws {
        try recoveryIsBounded()
        let input = try unwrap(input, "the injector")
        let shell = try unwrap(shell, "the shell")
        let path = "\(root)/work/recover-me.txt"
        try "original\n".write(toFile: path, atomically: false, encoding: .utf8)
        workspace.openFile(path)
        var opened: FileTab?
        try await until("the file's tab") { [self] in
            if case .file(let file)? = workspace.selectedProject?.focusedContent, file.path == path { opened = file }
            return opened != nil
        }
        let file = try unwrap(opened, "the file's tab")
        let editor = try unwrap(fileSurface(file), "its editor")
        try await until("the editor on screen") { gtk_widget_get_mapped(editor.sourceView) != 0 }
        try await placeAndFocusWindow()
        editor.focus()
        try await until("the editor's keyboard") { [self] in focusedWidget() == editor.sourceView }
        input.type("kept ")
        try await until("the edit") { file.isDirty }

        // The same file in a second pane, beside a new terminal: one
        // document, so one copy.
        workspace.newSession()
        let other = try unwrap(workspace.openFileToSide(path), "the second pane on the file")
        expect(other !== file && other.document === file.document, "a second pane on the file shares its document")

        var quitHappened = false
        shell.onQuit = { quitHappened = true }
        // The app's signal handling, as `TerminalApplication` sets it up.
        TerminalApplication.quitOnSignals { [weak shell] in shell?.quit(.unattended) }
        kill(getpid(), SIGQUIT)
        try await until("the quit on SIGQUIT") { quitHappened }
        // A signal from here on stops the check rather than quitting a
        // shell that is gone.
        TerminalApplication.quitOnSignals { exit(1) }
        expect(quitHappened && window.isDestroyed, "a quit by SIGQUIT with an unsaved file does not wait to ask")
        let recovered = UnsavedRecovery.directory(in: paths)
        let sets = UnsavedRecovery.pendingSets(under: recovered)
        let set = try unwrap(sets.last, "a recovery set in \(recovered.path)")
        let copy = set.appendingPathComponent(String(path.dropFirst()))
        let copied = (try? String(contentsOf: copy, encoding: .utf8)) ?? ""
        expect(
            sets.count == 1 && copied.contains("kept ") && copied.contains("original"),
            "its buffer is kept under the state directory, at its own path (\(copy.path): \(copied.debugDescription))"
        )
        expect(
            !FileManager.default.fileExists(atPath: copy.path + ".2"),
            "once, though two panes show it"
        )
        expect(
            Self.mode(of: copy.path) == 0o600 && Self.mode(of: set.path) == 0o700 && Self.mode(of: recovered.path) == 0o700,
            "the copy is 0600 in 0700 directories"
        )
        expect((try? String(contentsOfFile: path, encoding: .utf8)) == "original\n", "and the file itself is untouched")

        _ = try await relaunch()
        let told = AppText.recoveredUnsavedCopies(at: set.path)
        try await until("the recovery toast") { [self] in recorder.toasts(in: window).contains(told) }
        expect(
            UnsavedRecovery.pendingSets(under: recovered).isEmpty,
            "the next launch says where the copies are, once"
        )
        // The restored tab is the file as it is on disk, with nothing to
        // ask about before the next step closes it.
        try await until("the restored file loaded", timeout: 8) { [self] in
            workspace.projects.flatMap(\.unsavedContents).isEmpty
        }
    }

    /// The recovery copies' bounds, on documents made up for it in a
    /// directory of the check's own: a document shown twice is collected
    /// once; one too large is never copied out of its buffer to find out;
    /// a quit that could copy nothing leaves no set behind, and an empty
    /// set is never announced.
    func recoveryIsBounded() throws {
        let directory = URL(fileURLWithPath: "\(root)/tmp/recovery-bounds", isDirectory: true)
        let document = FileDocument(path: "\(root)/work/twice.txt")
        document.setText("shown twice\n")
        let first = FileTab(document: document)
        let second = FileTab(document: document)
        let collected = UnsavedRecovery.documents(of: [.file(first), .file(second)])
        expect(collected.count == 1 && collected.first?.characterCount == 12, "a document in two panes is one to recover")

        var copiedOut = false
        let huge = UnsavedRecovery.Document(
            path: "\(root)/work/huge.txt", host: nil, characterCount: UnsavedRecovery.maximumBytes + 1,
            text: { copiedOut = true; return "" }
        )
        let tooLarge = UnsavedRecovery.write([huge], under: directory)
        expect(
            !copiedOut && tooLarge.written.isEmpty && tooLarge.skipped.count == 1,
            "a buffer longer than the bound is skipped without being copied out"
        )

        // A name no file system takes, under a directory the write makes.
        let unwritable = UnsavedRecovery.Document(
            path: "\(root)/work/deep/" + String(repeating: "n", count: 300), host: nil, characterCount: 4,
            text: { "lost" }
        )
        let failed = UnsavedRecovery.write([huge, unwritable], under: directory)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? ["?"]
        expect(
            failed.set == nil && failed.written.isEmpty && left.isEmpty
                && UnsavedRecovery.pendingSets(under: directory).isEmpty,
            "a quit that could copy nothing leaves no set to announce (\(left))"
        )
        let empty = directory.appendingPathComponent("2026-01-01-000000-1", isDirectory: true)
        try FileManager.default.createDirectory(at: empty.appendingPathComponent("sub"), withIntermediateDirectories: true)
        expect(UnsavedRecovery.pendingSets(under: directory).isEmpty, "and a set with no copy in it is never announced")
    }

    static func mode(of path: String) -> mode_t? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return info.st_mode & 0o777
    }
}
