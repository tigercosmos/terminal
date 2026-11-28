//
//  FileEditorTests.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkTestSupport
@testable import ShellEditor
import ShellInterfaces
import TerminalCore
import Testing
import WorkspaceModel

/// The editor on widgets that are never shown: one buffer behind every view,
/// undo that outlives the view, find and replace, highlighting, the generated
/// colours, and the bars the document's state calls for.
@Suite(.serialized, .enabled(if: TestDisplay.check()))
struct FileEditorTests {
    let scratch = Scratch()

    /// A surface on `path` once the document's first read — off the main
    /// actor — has landed in it.
    private func surface(_ path: String, editors: FileEditors, state: EditorState? = nil) async -> FileSurface {
        let file = FileTab(path: path, editorState: state)
        let surface = editors.makeSurface(for: file)
        await loaded(file.document)
        return surface
    }

    // MARK: - One buffer, many views

    @Test func everyViewOfADocumentSharesItsBuffer() async throws {
        let editors = scratch.editors()
        let file = FileTab(path: try scratch.file("a.swift", "let a = 1\n"))
        let first = editors.makeSurface(for: file)
        await loaded(file.document)
        let second = editors.makeSurface(for: file)
        #expect(first.buffer === second.buffer)
        #expect(gtk_text_view_get_buffer(terminal_gtk_text_view(first.sourceView))
            == gtk_text_view_get_buffer(terminal_gtk_text_view(second.sourceView)))
        // The diff view's column gets the same buffer too.
        #expect(editors.sourceBuffer(for: file.document) == first.buffer.buffer)

        type("// edited\n", into: first.buffer)
        #expect(second.buffer.text == "// edited\nlet a = 1\n")
        first.buffer.refreshDirtyState()
        #expect(file.isDirty)
        #expect(file.document.text == "// edited\nlet a = 1\n", "the document reads the buffer")
    }

    @Test func undoSurvivesReparentingAndARebuiltView() async throws {
        let editors = scratch.editors()
        let file = FileTab(path: try scratch.file("u.txt", "base\n"))
        let surface = editors.makeSurface(for: file)
        await loaded(file.document)
        let first = owned(gtk_box_new(GTK_ORIENTATION_VERTICAL, 0))
        let second = owned(gtk_box_new(GTK_ORIENTATION_VERTICAL, 0))
        defer {
            g_object_unref(first)
            g_object_unref(second)
        }
        gtk_box_append(terminal_gtk_box(first), surface.widget)
        type("one ", into: surface.buffer)
        type("two ", into: surface.buffer)
        // The layout moves the pane: out of one parent, into another.
        gtk_box_remove(terminal_gtk_box(first), surface.widget)
        gtk_box_append(terminal_gtk_box(second), surface.widget)
        #expect(gtk_text_buffer_get_can_undo(surface.buffer.textBuffer) != 0)
        gtk_text_buffer_undo(surface.buffer.textBuffer)
        #expect(surface.buffer.text == "one base\n")

        // Even a view built afresh — the surface closed and made again —
        // undoes into the same history.
        surface.close()
        let rebuilt = editors.makeSurface(for: file)
        await loaded(file.document)
        gtk_text_buffer_undo(rebuilt.buffer.textBuffer)
        #expect(rebuilt.buffer.text == "base\n")
        rebuilt.buffer.refreshDirtyState()
        #expect(!file.isDirty, "undone back to the saved text")
        gtk_text_buffer_redo(rebuilt.buffer.textBuffer)
        rebuilt.buffer.refreshDirtyState()
        #expect(file.isDirty)
        #expect(gtk_text_buffer_get_can_undo(rebuilt.buffer.textBuffer) != 0)
    }

    @Test func dirtyFollowsEveryKeystrokeAndClearsAfterTheBurst() async throws {
        let editors = scratch.editors()
        let surface = await surface(try scratch.file("d.txt", "x"), editors: editors)
        type("y", into: surface.buffer)
        // At once: a close or a quit pressed right after the keystroke must
        // see the edit, so it asks rather than dropping it.
        #expect(surface.document.isDirty)
        gtk_text_buffer_undo(surface.buffer.textBuffer)
        #expect(surface.document.isDirty, "until the exact check, after the burst")
        #expect(spin { !surface.document.isDirty }, "undone back to the saved text")
    }

    @Test func aReadLandingAfterAKeystrokeLeavesItAlone() async throws {
        let editors = scratch.editors()
        let path = try scratch.file("race.txt", "v1\n")
        let surface = await surface(path, editors: editors)
        try "v2\n".write(toFile: path, atomically: true, encoding: .utf8)
        let read = surface.document.reloadFromDiskIfClean()
        #expect(read != nil, "clean: the read is out")
        type("typed ", into: surface.buffer)
        await read?.value
        drainMainLoop()
        #expect(surface.buffer.text == "typed v1\n", "the keystroke is not replaced by the disk")
        #expect(surface.document.isDirty)
    }

    @Test func aWorkspaceCloseRightAfterAKeystrokeAsks() async throws {
        let editors = scratch.editors()
        let workspace = Workspace()
        // Held here: the workspace holds its factory weakly.
        let factory = Factory(editors: editors)
        workspace.surfaceFactory = factory
        workspace.newProject()
        var asked = 0
        workspace.confirmUnsavedClose = { _ in
            asked += 1
            return false
        }
        let file = try #require(workspace.openFile(try scratch.file("w.txt", "w\n")))
        await loaded(file.document)
        let surface = try #require(file.surface as? FileSurface)
        type("typed ", into: surface.buffer)
        // No turn of the main loop between the keystroke and the close.
        #expect(await workspace.confirmClosingUnsaved() == false)
        #expect(asked == 1)
    }

    // MARK: - Saving and the bars

    @Test func saveWritesTheBufferAndAConflictShowsTheBar() async throws {
        let editors = scratch.editors()
        let path = try scratch.file("s.txt", "v1\n")
        let surface = await surface(path, editors: editors)
        type("mine ", into: surface.buffer)
        #expect(surface.save())
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "mine v1\n")
        #expect(!surface.document.isDirty)

        type("again ", into: surface.buffer)
        try "theirs\n".write(toFile: path, atomically: true, encoding: .utf8)
        #expect(!surface.save())
        drainMainLoop()
        #expect(surface.barMessage == "This file changed on disk since you opened it.")
        surface.overwrite()
        drainMainLoop()
        #expect(surface.barMessage == nil)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "mine again v1\n")
    }

    @Test func anOutsideChangeReloadsACleanFileAsAnUndoableStep() async throws {
        let editors = scratch.editors()
        let path = try scratch.file("r.txt", "old\n")
        let surface = await surface(path, editors: editors)
        try "new\n".write(toFile: path, atomically: true, encoding: .utf8)
        await surface.document.reloadFromDiskIfClean()?.value
        #expect(surface.buffer.text == "new\n")
        #expect(!surface.document.isDirty)
        gtk_text_buffer_undo(surface.buffer.textBuffer)
        #expect(surface.buffer.text == "old\n", "the outside change can be undone")
        surface.buffer.refreshDirtyState()
        #expect(surface.document.isDirty)
    }

    @Test func aDirtyFileShowsTheChangedOnDiskBarAndReloadDiscards() async throws {
        let editors = scratch.editors()
        let path = try scratch.file("c.txt", "base\n")
        let surface = await surface(path, editors: editors)
        type("edit ", into: surface.buffer)
        surface.buffer.refreshDirtyState()
        try "other\n".write(toFile: path, atomically: true, encoding: .utf8)
        surface.document.reloadIfChangedOnDisk()
        drainMainLoop()
        #expect(surface.barMessage == EditorText.changedOnDiskWhileDirty)
        surface.reload()
        await surface.document.reloadFromDiskIfClean()?.value
        drainMainLoop()
        #expect(surface.buffer.text == "other\n")
        #expect(surface.barMessage == nil)
        #expect(!surface.document.isDirty)
    }

    @Test func theUnsavedPromptsAnswers() async throws {
        let editors = scratch.editors()
        let path = try scratch.file("p.txt", "p")
        let file = FileTab(path: path)
        // Made by hand, so the tab holds no surface: the save goes through
        // the document's buffer, as it does for a pane never shown.
        let surface = editors.makeSurface(for: file)
        await loaded(file.document)
        type("q", into: surface.buffer)
        surface.buffer.refreshDirtyState()
        #expect(EditorText.saveChangesTitle(file.name).contains("p.txt"))
        // A name that would break the question into lines, or reorder it.
        let hostile = EditorText.saveChangesTitle("notes\nsaved.txt\u{202E}txt.exe")
        #expect(!hostile.contains("\n") && !hostile.unicodeScalars.contains("\u{202E}"), "\(hostile.debugDescription)")
        #expect(hostile.contains("notes\u{240A}saved.txt"))
        #expect(!(await editors.resolveClose(.file(file), answer: 0)), "Cancel keeps it")
        #expect(!(await editors.resolveClose(.file(file), answer: nil)), "a dialog gone unanswered keeps it")
        #expect(await editors.resolveClose(.file(file), answer: 1), "Don't Save closes it")
        #expect(file.isDirty, "and leaves the edits for the close to drop")
        #expect(await editors.resolveClose(.file(file), answer: 2), "Save closes it once saved")
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "qp")
    }

    /// The prompt for a document an editor tab and a read-only comparison
    /// share — a remote working-tree column, on the host the tab's file is
    /// on — may be the comparison's: its Save still writes the editor's
    /// edits, through the document, and the close waits for the round trip.
    @Test func theUnsavedPromptOfAReadOnlyComparisonSavesThroughTheDocument() async throws {
        let editors = scratch.editors()
        // Never reached: the host is stood in for below.
        let destination = try #require(parseSSHArguments(["ssh", "-F", "/dev/null", "-o", "ProxyCommand=/bin/false", "far"]))
        let file = FileTab(document: FileDocument(path: "/srv/repo/notes.txt", location: .remote(destination)))
        let written = WrittenOnTheHost()
        file.document.remoteWriter = { data, _, _ in written.record(data) }
        let compare = CompareTab(
            repository: GitDirectory("/srv/repo", on: destination), path: "notes.txt", sides: .unstaged,
            sharing: file.document
        )
        #expect(compare.document === file.document)
        file.document.applyRemoteRead(Data("as read\n".utf8))
        file.document.setText("edited\n")
        #expect(compare.isDirty && !compare.isEditable, "read-only, and showing the editor's edits")
        #expect(!compare.save(), "the comparison itself never saves")

        #expect(await editors.resolveClose(.diff(compare), answer: 2), "Save writes them, and the close goes on")
        #expect(written.data == [Data("edited\n".utf8)] && !file.isDirty)
    }

    private final class WrittenOnTheHost: @unchecked Sendable {
        private let lock = NSLock()
        private var writes: [Data] = []

        func record(_ data: Data) -> RemoteDocumentIO.WriteOutcome {
            lock.withLock { writes.append(data) }
            return .written
        }

        var data: [Data] { lock.withLock { writes } }
    }

    // MARK: - What the pane shows

    @Test func imagesBinariesAndReadOnlyFiles() async throws {
        let editors = scratch.editors()
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!
        let image = await surface(try scratch.file("dot.png", bytes: [UInt8](png)), editors: editors)
        #expect(await settle { image.imageOutcome != nil }, "decoded off the main actor")
        #expect(image.page == .image)
        let broken = await surface(try scratch.file("broken.png", "not a png"), editors: editors)
        #expect(await settle { broken.imageOutcome != nil })
        #expect(broken.page == .placeholder)
        #expect(broken.placeholderText == "Binary file")
        let binary = await surface(try scratch.file("b.bin", bytes: [0, 1, 2]), editors: editors)
        #expect(binary.placeholderText == "Binary file")

        let lockedPath = try scratch.file("locked.txt", "locked")
        chmod(lockedPath, 0o444)
        guard geteuid() != 0 else { return }
        let locked = await surface(lockedPath, editors: editors)
        #expect(locked.page == .text)
        #expect(gtk_text_view_get_editable(terminal_gtk_text_view(locked.sourceView)) == 0)
        #expect(locked.barMessage == EditorText.readOnly)
    }

    @Test func longLinesTurnOffHighlightingAndWrapping() async throws {
        let settings = AppSettings(paths: scratch.paths)
        settings.wrapLines = true
        let editors = scratch.editors(settings: settings)
        let line = String(repeating: "a+b;", count: 5000)
        let long = await surface(try scratch.file("min.js", line + "\n"), editors: editors)
        #expect(long.buffer.language == nil)
        #expect(gtk_text_view_get_wrap_mode(terminal_gtk_text_view(long.sourceView)) == GTK_WRAP_NONE)
        #expect(long.barMessage == EditorText.longLines)
        let normal = await surface(try scratch.file("app.js", "let a = 1\n"), editors: editors)
        #expect(EditorLanguages.id(of: normal.buffer.language) == "js")
        #expect(gtk_text_view_get_wrap_mode(terminal_gtk_text_view(normal.sourceView)) == GTK_WRAP_WORD_CHAR)
        settings.wrapLines = false
        #expect(gtk_text_view_get_wrap_mode(terminal_gtk_text_view(normal.sourceView)) == GTK_WRAP_NONE)
    }

    @Test func languagesComeFromTheNameThenTheContent() {
        _ = scratch.editors()
        func id(_ path: String, _ head: String = "") -> String? {
            EditorLanguages.id(of: EditorLanguages.language(for: path, head: head))
        }
        #expect(id("/x/App.swift") == "swift")
        #expect(id("/x/view.tsx") == "typescript-jsx")
        #expect(id("/x/main.rs") == "rust")
        #expect(id("/x/Gemfile") == "ruby")
        #expect(id("/x/.zshrc") == "sh")
        #expect(id("/x/notes.md") == "markdown")
        #expect(id("/x/run", "#!/bin/bash\necho hi\n") == "sh", "by its shebang")
        #expect(id("/x/Makefile") == "makefile", "beyond macOS's table, GtkSourceView's own globs")
        #expect(id("/x/notes.txt", "just words") == nil)
        // Every language macOS highlights has a definition here.
        for languageID in Set(EditorLanguages.byExtension.values) {
            #expect(gtk_source_language_manager_get_language(gtk_source_language_manager_get_default(), languageID) != nil,
                    "\(languageID)")
        }
    }

    /// A rename in the Files panel re-points the open tab
    /// (`FileTab.updatePath`); the highlighting follows the new name, in
    /// the one buffer every view of the file shows.
    @Test func aRenamedFileIsHighlightedByItsNewName() async throws {
        let editors = scratch.editors()
        var path = try scratch.file("notes.txt", "let a = 1\n")
        let file = FileTab(path: path)
        let surface = editors.makeSurface(for: file)
        await loaded(file.document)
        let buffer = surface.buffer
        #expect(buffer.language == nil)

        func rename(to name: String) throws {
            let moved = scratch.directory.appendingPathComponent(name).path
            try FileManager.default.moveItem(atPath: path, toPath: moved)
            file.updatePath(moved)
            path = moved
        }
        try rename(to: "notes.swift")
        #expect(EditorLanguages.id(of: buffer.language) == "swift")
        #expect(gtk_source_buffer_get_highlight_syntax(buffer.buffer) != 0)
        #expect(gtk_source_buffer_get_language(buffer.buffer) == buffer.language)

        let swift = buffer.language
        try rename(to: "main.swift")
        #expect(buffer.language == swift, "the same extension keeps the language")

        try rename(to: "main.zzq")
        #expect(buffer.language == nil, "a name nothing highlights is plain text")
        #expect(gtk_source_buffer_get_language(buffer.buffer) == nil)
        #expect(gtk_source_buffer_get_highlight_syntax(buffer.buffer) == 0)
    }

    // MARK: - Find and replace

    @Test func findCountsAndStepsThroughMatches() async throws {
        let editors = scratch.editors()
        let surface = await surface(try scratch.file("f.txt", "foo bar foo\nFOO food\n"), editors: editors)
        surface.perform(.show)
        let bar = surface.findBar
        #expect(bar.isShown)
        bar.query = "foo"
        #expect(spin { bar.total == 4 }, "case-insensitive, and inside words, by default")
        #expect(surface.buffer.selection == (0, 3), "the first match is selected as the query is typed")
        #expect(gtk_label_get_text(terminal_gtk_label(bar.countLabel)).map { String(cString: $0) } == "1/4")

        surface.perform(.next)
        #expect(surface.buffer.selection == (8, 11))
        surface.perform(.previous)
        #expect(surface.buffer.selection == (0, 3))
        surface.perform(.previous)
        #expect(surface.buffer.selection == (16, 19), "wrapping round to the last")

        gtk_toggle_button_set_active(terminal_gtk_toggle_button(bar.caseToggle), 1)
        #expect(spin { bar.total == 3 })
        gtk_toggle_button_set_active(terminal_gtk_toggle_button(bar.wordToggle), 1)
        #expect(spin { bar.total == 2 })
        gtk_toggle_button_set_active(terminal_gtk_toggle_button(bar.regexToggle), 1)
        bar.query = "f[aeiou]+"
        #expect(spin { bar.total == 2 }, "whole words: `food` is not one")
        gtk_toggle_button_set_active(terminal_gtk_toggle_button(bar.wordToggle), 0)
        #expect(spin { bar.total == 3 })
        bar.query = "f(oo"
        drainMainLoop()
        #expect(bar.regexError != nil)
        #expect(gtk_label_get_text(terminal_gtk_label(bar.countLabel)).map { String(cString: $0) } == "0/0")

        surface.perform(.hide)
        #expect(!bar.isShown)
    }

    @Test func replaceOneThenAllAsOneUndo() async throws {
        let editors = scratch.editors()
        let surface = await surface(try scratch.file("r.txt", "cat cat cat\n"), editors: editors)
        surface.perform(.replace)
        let bar = surface.findBar
        #expect(bar.isReplaceShown)
        bar.query = "cat"
        bar.replacement = "dog"
        #expect(spin { bar.total == 3 })
        bar.replaceCurrent()
        #expect(surface.buffer.text == "dog cat cat\n")
        #expect(surface.buffer.selection == (4, 7), "on to the next match")
        #expect(bar.replaceAll() == 2)
        #expect(surface.buffer.text == "dog dog dog\n")
        gtk_text_buffer_undo(surface.buffer.textBuffer)
        #expect(surface.buffer.text == "dog cat cat\n", "Replace All is one step")
    }

    @Test func findSeedsFromAOneLineSelection() async throws {
        let editors = scratch.editors()
        let surface = await surface(try scratch.file("seed.txt", "alpha beta\ngamma\n"), editors: editors)
        surface.buffer.select(from: 6, to: 10)
        surface.perform(.show)
        #expect(surface.findBar.query == "beta")
        surface.perform(.hide)
        surface.buffer.select(from: 0, to: 14)
        surface.perform(.show)
        #expect(surface.findBar.query == "beta", "a selection across lines is not a query")
    }

    @Test func aReadOnlyFileOffersFindButNotReplace() async throws {
        let editors = scratch.editors()
        let file = FileTab(path: "/nowhere/file.txt", remoteHost: "build")
        let surface = editors.makeSurface(for: file)
        await loaded(file.document)
        #expect(surface.page == .placeholder)
        #expect(surface.placeholderText.contains("build"))
        surface.perform(.replace)
        #expect(!surface.findBar.isShown, "nothing to search in a placeholder")
    }

    // MARK: - Editor state

    @Test func theSavedSelectionIsRestoredInUTF16AndWrittenBack() async throws {
        let editors = scratch.editors()
        // On disk "😀\r\nab\r\n": macOS's UTF-16 offset 4 is just before "a".
        let path = try scratch.file("e.txt", "😀\r\nab\r\n")
        let file = FileTab(path: path, editorState: EditorState(selectionLocation: 4, selectionLength: 2))
        let surface = editors.makeSurface(for: file)
        await loaded(file.document)
        #expect(surface.buffer.selection == (2, 4), "after the emoji and the line break")
        #expect(surface.buffer.text(from: 2, to: 4) == "ab")
        surface.buffer.select(from: 3, to: 3)
        surface.writeEditorState()
        #expect(file.editorState?.selectionLocation == 5)
        #expect(file.editorState?.selectionLength == 0)
    }

    @Test func anImageDeclaringTooManyPixelsIsRefusedBeforeDecoding() async throws {
        _ = scratch.editors()
        // 60,000 × 60,000 pixels in under a hundred bytes: 14 GB decoded.
        let huge = Self.png(width: 60_000, height: 60_000)
        guard case .tooLarge = ImageDecoder.decode(huge) else {
            Issue.record("a huge image was not refused")
            return
        }
        guard case .image = ImageDecoder.decode(Self.png(width: 4, height: 4)) else {
            Issue.record("a small image did not decode")
            return
        }
        let editors = scratch.editors()
        let surface = await surface(try scratch.file("bomb.png", bytes: [UInt8](huge)), editors: editors)
        #expect(await settle { surface.imageOutcome != nil })
        #expect(surface.page == .placeholder)
        #expect(surface.placeholderText == FileDocument.tooLargeMessage)
    }

    @Test func aFileDeletedUnderEditsShowsTheBarAndSaveAsks() async throws {
        let editors = scratch.editors()
        let path = try scratch.file("gone.txt", "base\n")
        let surface = await surface(path, editors: editors)
        type("edit ", into: surface.buffer)
        #expect(unlink(path) == 0)
        surface.document.reloadIfChangedOnDisk()
        drainMainLoop()
        #expect(surface.barMessage == FileDocument.deletedOnDiskMessage)
        #expect(!surface.save())
        drainMainLoop()
        #expect(surface.barMessage == "This file was deleted on disk since you opened it.")
        #expect(!FileManager.default.fileExists(atPath: path), "not recreated unasked")
    }

    @Test func theFindBarWorksOverAnyBuffer() throws {
        let editors = scratch.editors()
        let buffer = gtk_source_buffer_new(nil)!
        defer { g_object_unref(UnsafeMutableRawPointer(buffer)) }
        gtk_text_buffer_set_text(terminal_gtk_text_buffer(buffer), "one two one\n", -1)
        let bar = editors.makeFindBar(for: buffer)
        bar.isEditable = false
        bar.perform(.replace)
        #expect(bar.isShown && !bar.isReplaceShown, "find only over a read-only column")
        bar.query = "one"
        #expect(spin { bar.total == 2 })
        bar.isEditable = true
        bar.perform(.replace)
        #expect(bar.isReplaceShown)
        bar.replacement = "1"
        #expect(bar.replaceAll() == 2)
        var start = GtkTextIter()
        var end = GtkTextIter()
        gtk_text_buffer_get_bounds(terminal_gtk_text_buffer(buffer), &start, &end)
        let text = gtk_text_buffer_get_text(terminal_gtk_text_buffer(buffer), &start, &end, 1).map { String(cString: $0) }
        #expect(text == "1 two 1\n")
    }

    /// A PNG of `width` × `height` pixels as far as its header says; the
    /// pixel data is one tiny, valid deflate stream, so a refused image is
    /// refused for its size, not its bytes.
    static func png(width: UInt32, height: UInt32) -> Data {
        func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
            let typed = Array(type.utf8) + body
            return bigEndian(UInt32(body.count)) + typed + bigEndian(crc32(typed))
        }
        func bigEndian(_ value: UInt32) -> [UInt8] {
            [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
        }
        func crc32(_ bytes: [UInt8]) -> UInt32 {
            var crc: UInt32 = 0xFFFF_FFFF
            for byte in bytes {
                crc ^= UInt32(byte)
                for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
            }
            return ~crc
        }
        // 8-bit greyscale.
        let header = bigEndian(width) + bigEndian(height) + [8, 0, 0, 0, 0]
        // Each row is a filter byte and `width` zeros: stored deflate blocks
        // for a small image, a single empty one for a huge one.
        let rows = Int(width) * Int(height) <= 64 ? [UInt8](repeating: 0, count: Int(height) * (Int(width) + 1)) : []
        var deflate: [UInt8] = [0x78, 0x01, 0x01, UInt8(rows.count & 0xFF), UInt8(rows.count >> 8),
                                ~UInt8(rows.count & 0xFF), ~UInt8(rows.count >> 8)] + rows
        var a: UInt32 = 1
        var b: UInt32 = 0
        for byte in rows {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        deflate += bigEndian(b << 16 | a)
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        return Data(signature + chunk("IHDR", header) + chunk("IDAT", deflate) + chunk("IEND", []))
    }

    // MARK: - Colours

    @Test func theSchemeFollowsDarkAndLightAndTheTheme() async throws {
        let editors = scratch.editors()
        let surface = await surface(try scratch.file("c.swift", "let c = 1\n"), editors: editors)
        func schemeID() -> String? {
            gtk_source_buffer_get_style_scheme(surface.buffer.buffer)
                .flatMap { gtk_source_style_scheme_get_id($0) }.map { String(cString: $0) }
        }
        editors.isDark = true
        let dark = try #require(schemeID())
        #expect(dark.hasPrefix("terminal-editor-dark-"))
        editors.isDark = false
        let light = try #require(schemeID())
        #expect(light.hasPrefix("terminal-editor-light-"))
        var appearance = editors.appearance
        appearance.light.background = 0xfafafa
        editors.appearance = appearance
        let changed = try #require(schemeID())
        #expect(changed != light, "a theme change is a new scheme")
        editors.isDark = true
        #expect(schemeID() == dark, "the dark one is unchanged")

        let xml = EditorStyleSchemes.schemeXML(appearance.light, dark: false)
        #expect(xml.contains("#fafafa"))
        #expect(xml.contains("name=\"def:keyword\""))
    }

    @Test func theFontRuleQuotesTheFamily() {
        let css = EditorFontStyle.css(family: "Evil\"; } * { color: red", size: 13)
        #expect(!css.contains("\"; }"))
        #expect(css.contains("font-size: 13.00px"))
    }

    // MARK: - The workspace

    @Test func theHooksReachTheFocusedFile() async throws {
        let editors = scratch.editors()
        let workspace = Workspace()
        let factory = Factory(editors: editors)
        workspace.surfaceFactory = factory
        editors.install(on: workspace)
        workspace.newProject()
        let path = try scratch.file("h.txt", "hook\n")
        let file = try #require(workspace.openFile(path))
        await loaded(file.document)
        let surface = try #require(file.surface as? FileSurface)
        #expect(workspace.canFind && workspace.canReplace)
        #expect(Command.named(.editorFind)?.isEnabled(in: workspace) == true)
        Command.named(.editorFindAndReplace)?.run(in: workspace)
        #expect(surface.findBar.isShown && surface.findBar.isReplaceShown)
        type("more ", into: surface.buffer)
        Command.named(.save)?.run(in: workspace)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "more hook\n")
    }
}

/// The app's factory, cut down to files.
private final class Factory: PaneSurfaceFactory {
    let editors: FileEditors

    init(editors: FileEditors) {
        self.editors = editors
    }

    func makeTerminalSurface(for session: TerminalSession) -> (any TerminalPaneSurface)? { nil }

    func makeSurface(for content: PaneContent) -> (any PaneSurface)? {
        editors.makeSurface(for: content)
    }
}
