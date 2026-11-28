//
//  FileManagerTrashBindingTests.swift
//  TerminalCore
//

import Foundation
import Testing

@testable import TerminalCore

#if os(Linux)
import Glibc

/// The Linux trash moves what it looked at, and never replaces what is
/// already in the Trash. Each test's directory is left behind in the
/// temporary directory, never removed as a tree.
struct FileManagerTrashBindingTests {
    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trash-binding-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.resolvingSymlinksInPath()
    }

    /// `current` points at checkout A when the item is looked at, and an
    /// agent repoints it at checkout B before the move. The move used the
    /// path again, so B's file went to the Trash under a record naming A's.
    @Test func aParentRepointedBeforeTheMoveStillMovesWhatWasLookedAt() throws {
        let root = try scratch()
        let dataHome = root.appendingPathComponent("data").path
        for checkout in ["A", "B"] {
            let folder = root.appendingPathComponent(checkout, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("\(checkout)'s draft".utf8).write(to: folder.appendingPathComponent("draft.txt"))
        }
        let current = root.appendingPathComponent("current").path
        try FileManager.default.createSymbolicLink(atPath: current, withDestinationPath: "A")

        var repointed = false
        let trashed = try FileManager.default.trashItem(
            at: URL(fileURLWithPath: current).appendingPathComponent("draft.txt"),
            dataHome: dataHome,
            beforeMove: {
                guard !repointed else { return }
                repointed = true
                let next = root.appendingPathComponent("next").path
                try? FileManager.default.createSymbolicLink(atPath: next, withDestinationPath: "B")
                #expect(rename(next, current) == 0)
            }
        )

        #expect(repointed)
        #expect(FileManager.default.contents(atPath: trashed) == Data("A's draft".utf8))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("A/draft.txt").path))
        #expect(FileManager.default.contents(atPath: root.appendingPathComponent("B/draft.txt").path)
            == Data("B's draft".utf8))
        let info = try String(contentsOfFile: dataHome + "/Trash/info/draft.txt.trashinfo", encoding: .utf8)
        #expect(info.hasPrefix("[Trash Info]\nPath=\(root.path)/A/draft.txt\n"))
    }

    /// Where `RENAME_NOREPLACE` is refused, the fallback was a plain
    /// `rename`, which replaced whatever another program had put at the
    /// claimed name since — an item trashed before, lost. A file now takes
    /// the name with `link`, which fails on a name that exists, and the next
    /// free name is taken.
    @Test func withoutNoReplaceAFileNeverReplacesWhatTookItsName() throws {
        let root = try scratch()
        let dataHome = root.appendingPathComponent("data").path
        let item = root.appendingPathComponent("notes.txt")
        try Data("mine".utf8).write(to: item)
        let claimed = dataHome + "/Trash/files/notes.txt"

        var planted = false
        let trashed = try FileManager.default.trashItem(
            at: item, dataHome: dataHome,
            beforeMove: {
                guard !planted else { return }
                planted = true
                #expect(FileManager.default.createFile(atPath: claimed, contents: Data("someone else's".utf8)))
            },
            noReplaceFlag: false
        )

        #expect(FileManager.default.contents(atPath: claimed) == Data("someone else's".utf8))
        #expect(trashed == dataHome + "/Trash/files/notes 1.txt")
        #expect(FileManager.default.contents(atPath: trashed) == Data("mine".utf8))
        #expect(!FileManager.default.fileExists(atPath: item.path))
        var status = stat()
        #expect(lstat(trashed, &status) == 0 && status.st_nlink == 1)
        #expect(!FileManager.default.fileExists(atPath: dataHome + "/Trash/info/notes.txt.trashinfo"))
    }

    /// A directory takes the name by making an empty directory there first;
    /// `rename` then replaces only that.
    @Test func withoutNoReplaceADirectoryNeverReplacesWhatTookItsName() throws {
        let root = try scratch()
        let dataHome = root.appendingPathComponent("data").path
        let folder = root.appendingPathComponent("build", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("output".utf8).write(to: folder.appendingPathComponent("out.txt"))
        let claimed = dataHome + "/Trash/files/build"

        var planted = false
        let trashed = try FileManager.default.trashItem(
            at: folder, dataHome: dataHome,
            beforeMove: {
                guard !planted else { return }
                planted = true
                #expect(FileManager.default.createFile(atPath: claimed, contents: Data("someone else's".utf8)))
            },
            noReplaceFlag: false
        )

        #expect(FileManager.default.contents(atPath: claimed) == Data("someone else's".utf8))
        #expect(trashed == dataHome + "/Trash/files/build 1")
        #expect(FileManager.default.contents(atPath: trashed + "/out.txt") == Data("output".utf8))
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    /// Anything that is not a directory — a symlink here — takes the name by
    /// replacing an empty placeholder file made there first, so it too never
    /// replaces what took its name.
    @Test func withoutNoReplaceASymlinkNeverReplacesWhatTookItsName() throws {
        let root = try scratch()
        let dataHome = root.appendingPathComponent("data").path
        let link = root.appendingPathComponent("link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "elsewhere")
        let claimed = dataHome + "/Trash/files/link"

        var planted = false
        let trashed = try FileManager.default.trashItem(
            at: URL(fileURLWithPath: link), dataHome: dataHome,
            beforeMove: {
                guard !planted else { return }
                planted = true
                #expect(FileManager.default.createFile(atPath: claimed, contents: Data("someone else's".utf8)))
            },
            noReplaceFlag: false
        )

        #expect(FileManager.default.contents(atPath: claimed) == Data("someone else's".utf8))
        #expect(trashed == dataHome + "/Trash/files/link 1")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: trashed)) == "elsewhere")
        var status = stat()
        #expect(lstat(link, &status) != 0 && errno == ENOENT)
        #expect(Self.leftovers(in: root).isEmpty)
    }

    /// The scenario: the name is checked, then an agent renames another file
    /// over it, then the move. The move took the agent's file — and where
    /// the fallback was a hard link and an unlink by name, deleted it with
    /// no copy in the Trash. The entry is now captured first and checked
    /// after; what was captured here is not what was looked at, so it goes
    /// back to its name untouched, and nothing reaches the Trash.
    @Test(arguments: [true, false])
    func aFileRenamedOverTheItemBeforeTheMoveIsPutBack(noReplaceFlag: Bool) throws {
        let root = try scratch()
        let dataHome = root.appendingPathComponent("data").path
        let item = root.appendingPathComponent("notes.txt")
        try Data("looked at".utf8).write(to: item)

        var replaced = false
        #expect(throws: CocoaError.self) {
            _ = try FileManager.default.trashItem(
                at: item, dataHome: dataHome,
                beforeCapture: {
                    replaced = true
                    let incoming = root.appendingPathComponent("incoming").path
                    #expect(FileManager.default.createFile(atPath: incoming, contents: Data("the agent's".utf8)))
                    #expect(rename(incoming, item.path) == 0)
                },
                noReplaceFlag: noReplaceFlag
            )
        }

        #expect(replaced)
        #expect(FileManager.default.contents(atPath: item.path) == Data("the agent's".utf8))
        #expect((try? FileManager.default.contentsOfDirectory(atPath: dataHome + "/Trash/files")) == [])
        #expect((try? FileManager.default.contentsOfDirectory(atPath: dataHome + "/Trash/info")) == [])
        #expect(Self.leftovers(in: root).isEmpty)
    }

    /// A directory swapped in the same way goes back too.
    @Test(arguments: [true, false])
    func aDirectoryRenamedOverTheItemBeforeTheMoveIsPutBack(noReplaceFlag: Bool) throws {
        let root = try scratch()
        let dataHome = root.appendingPathComponent("data").path
        let folder = root.appendingPathComponent("build", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        #expect(throws: CocoaError.self) {
            _ = try FileManager.default.trashItem(
                at: folder, dataHome: dataHome,
                beforeCapture: {
                    let incoming = root.appendingPathComponent("incoming", isDirectory: true)
                    try? FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
                    #expect(FileManager.default.createFile(
                        atPath: incoming.appendingPathComponent("kept.txt").path, contents: Data("kept".utf8)
                    ))
                    #expect(rmdir(folder.path) == 0)
                    #expect(rename(incoming.path, folder.path) == 0)
                },
                noReplaceFlag: noReplaceFlag
            )
        }

        #expect(FileManager.default.contents(atPath: folder.appendingPathComponent("kept.txt").path)
            == Data("kept".utf8))
        #expect((try? FileManager.default.contentsOfDirectory(atPath: dataHome + "/Trash/files")) == [])
        #expect(Self.leftovers(in: root).isEmpty)
    }

    /// Private names a capture left behind in `directory`.
    private static func leftovers(in directory: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix(".terminal-trash-") }
    }
}
#endif
