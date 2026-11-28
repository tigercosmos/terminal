//
//  CompareTabTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TestScratch
import Testing
@testable import WorkspaceModel

// Each test's repository is a `ScratchRepository` (`Tests/TestScratch`):
// its identity set locally, the user's and the system's Git configuration
// out of reach, left behind for the system to clear.

@MainActor
struct CompareTabTests {
    private func loaded(_ compare: CompareTab) async -> CompareTab {
        await compare.reload()?.value
        return compare
    }

    @Test func unstagedComparesTheIndexWithTheEditableWorkingTree() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("a.txt", "one\ntwo\n")
        try repo.commit("first")
        try repo.write("a.txt", "one\n2\n")
        let compare = await loaded(CompareTab(repository: repo.directory, path: "a.txt", sides: .unstaged))

        #expect(compare.hasLoaded && !compare.isLoading)
        #expect(compare.error == nil)
        #expect(compare.baseText == "one\ntwo\n")
        #expect(compare.workingText == "one\n2\n")
        #expect(compare.isEditable)
        #expect(compare.showsWorkingTree)
        #expect(compare.workingUnavailableReason == nil)
        #expect(compare.targetName == "Index")
        #expect(compare.workingName == "a.txt")
        #expect(compare.absolutePath == repo.file("a.txt"))
        #expect(compare.canBlame(.new) && !compare.canBlame(.old), "the index is not a commit")
        #expect(compare.baseRevision == 1)
    }

    @Test func editsMarkTheTabDirtyAndSaveWritesTheFile() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("a.txt", "one\n")
        try repo.commit("first")
        let compare = await loaded(CompareTab(repository: repo.directory, path: "a.txt", sides: .unstaged))
        #expect(!compare.isDirty)

        compare.document.setText("one\nedited\n")
        #expect(compare.isDirty, "the tab follows its document")
        #expect(compare.save())
        #expect(!compare.isDirty)
        #expect(try repo.read("a.txt") == "one\nedited\n")

        // Undoing back to the saved text is clean again.
        compare.document.setText("one\nedited again\n")
        compare.document.setText("one\nedited\n")
        #expect(!compare.isDirty)
    }

    @Test func aSaveOverAnOutsideChangeIsAConflict() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("a.txt", "one\n")
        try repo.commit("first")
        let compare = await loaded(CompareTab(repository: repo.directory, path: "a.txt", sides: .unstaged))
        compare.document.setText("mine\n")
        // An agent writes the file meanwhile: a different size, so the
        // change shows whatever the clock's resolution.
        try repo.write("a.txt", "theirs, longer\n")
        #expect(!compare.save())
        #expect(compare.document.saveConflict)
        #expect(try repo.read("a.txt") == "theirs, longer\n")
        #expect(compare.document.saveOverwritingChanges())
        #expect(try repo.read("a.txt") == "mine\n")
    }

    @Test func stagedComparesHeadWithAReadOnlyIndexSnapshot() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("a.txt", "head\n")
        try repo.commit("first")
        try repo.write("a.txt", "staged\n")
        try repo.git("add", "a.txt")
        try repo.write("a.txt", "working\n")
        let compare = await loaded(CompareTab(repository: repo.directory, path: "a.txt", sides: .staged))

        #expect(compare.baseText == "head\n")
        #expect(compare.workingText == "staged\n", "the index, not the file on disk")
        #expect(!compare.showsWorkingTree)
        #expect(!compare.isEditable)
        #expect(!compare.save())
        #expect(compare.targetName == "HEAD")
        #expect(compare.workingName == "Index")
        #expect(!compare.canBlame(.old) && !compare.canBlame(.new))
    }

    @Test func aCommitComparesWithItsParent() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("a.txt", "before\n")
        let parent = try repo.commit("first")
        try repo.write("a.txt", "after\n")
        let oid = try repo.commit("second")
        try repo.write("a.txt", "working\n")
        let compare = await loaded(CompareTab(
            repository: repo.directory, path: "a.txt",
            sides: .commit(oid: oid, parent: parent, shortHash: String(oid.prefix(7)))
        ))

        #expect(compare.baseText == "before\n")
        #expect(compare.workingText == "after\n")
        #expect(!compare.isEditable)
        #expect(compare.targetName == "Before")
        #expect(compare.workingName == String(oid.prefix(7)))
        #expect(compare.canBlame(.old) && !compare.canBlame(.new))
    }

    @Test func aRevisionIsBlamedAtThatCommit() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("a.txt", "kept\nold\n")
        let oid = try repo.commit("Add the file")
        try repo.write("a.txt", "kept\nnew\n")
        try repo.commit("Change it")
        let compare = await loaded(CompareTab(
            repository: repo.directory, path: "a.txt", sides: .revision(oid: oid, name: "main~1")
        ))

        #expect(compare.baseText == "kept\nold\n")
        #expect(compare.targetName == "main~1")
        #expect(compare.shortOID == String(oid.prefix(7)))
        #expect(compare.canBlame(.old) && compare.canBlame(.new))
        let blame = try #require(await compare.blame(line: 1, in: .old, contents: nil))
        #expect(blame.annotation.hasPrefix("Test Author, "))
        #expect(blame.annotation.hasSuffix(" • Add the file"))
        #expect(blame.tooltip.hasPrefix("Add the file\nTest Author — "))
        #expect(blame.tooltip.hasSuffix(String(oid.prefix(8))))
    }

    @Test func theEditableColumnIsBlamedAgainstItsBuffer() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("a.txt", "kept\n")
        try repo.commit("Add the file")
        let compare = await loaded(CompareTab(repository: repo.directory, path: "a.txt", sides: .unstaged))
        let committed = try #require(await compare.blame(line: 0, in: .new, contents: "kept\njust typed\n"))
        #expect(committed.annotation.hasSuffix(" • Add the file"))
        let typed = try #require(await compare.blame(line: 1, in: .new, contents: "kept\njust typed\n"))
        #expect(typed.tooltip == "Not committed yet")
    }

    @Test func anUntrackedFileHasNothingOnTheLeft() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("seed.txt", "seed\n")
        try repo.commit("first")
        try repo.write("new.txt", "brand new\n")
        let compare = await loaded(CompareTab(repository: repo.directory, path: "new.txt", sides: .untracked))
        #expect(compare.error == nil)
        #expect(compare.baseText.isEmpty)
        #expect(compare.workingText == "brand new\n")
        #expect(compare.targetName == "New File")
        #expect(compare.isEditable)
    }

    @Test func aDeletedFileIsTheComparisonNotAnError() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("gone.txt", "was here\n")
        try repo.commit("first")
        #expect(unlink(repo.file("gone.txt")) == 0)
        let compare = await loaded(CompareTab(repository: repo.directory, path: "gone.txt", sides: .unstaged))
        #expect(compare.baseText == "was here\n")
        #expect(compare.isDeletedFromWorkingTree)
        #expect(compare.workingUnavailableReason == nil)
        #expect(compare.workingText.isEmpty)
        #expect(!compare.isEditable, "nothing on disk to edit")
    }

    @Test func aBinaryTargetIsReportedRatherThanShownEmpty() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try Data([0x41, 0x00, 0x42]).write(to: URL(fileURLWithPath: repo.file("blob.bin")))
        try repo.commit("first")
        try repo.write("blob.bin", "text now\n")
        let compare = await loaded(CompareTab(repository: repo.directory, path: "blob.bin", sides: .unstaged))
        #expect(compare.error == "Binary file")
    }

    @Test func anUnreadableWorkingFileIsAReason() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("a.txt", "text\n")
        try repo.commit("first")
        try Data([0xff, 0xfe, 0x00, 0xd8, 0x00]).write(to: URL(fileURLWithPath: repo.file("a.txt")))
        let compare = await loaded(CompareTab(repository: repo.directory, path: "a.txt", sides: .unstaged))
        #expect(compare.workingUnavailableReason != nil)
        #expect(!compare.isEditable)
    }

    @Test func aRenamedFileReadsItsOldNameAtTheTarget() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("old-name.txt", "content\n")
        let oid = try repo.commit("first")
        try repo.git("mv", "old-name.txt", "new-name.txt")
        let compare = await loaded(CompareTab(
            repository: repo.directory, path: "new-name.txt", origPath: "old-name.txt",
            sides: .revision(oid: oid, name: "main")
        ))
        #expect(compare.baseText == "content\n")
        #expect(compare.workingText == "content\n")
    }

    @Test func aRestoredRemoteComparisonSaysWhereItIs() {
        let compare = CompareTab(repositoryPath: "/srv/repo", path: "a.txt", sides: .unstaged, remoteHost: "devbox")
        #expect(compare.reload() == nil)
        #expect(compare.hasLoaded)
        #expect(compare.error?.contains("devbox") == true)
        #expect(compare.remoteHost == "devbox")
        #expect(compare.repositoryPath == "/srv/repo")
        #expect(!compare.isEditable)
        #expect(!compare.canBlame(.new) && !compare.canBlame(.old))
    }

    @Test func nothingIsReadUntilReload() {
        let compare = CompareTab(repositoryPath: "/nonexistent-\(UUID().uuidString)", path: "a", sides: .unstaged)
        #expect(!compare.hasLoaded)
        #expect(compare.document.content == .notLoaded)
    }

    @Test func aRenameOnDiskRepointsTheEditableColumn() {
        let compare = CompareTab(repositoryPath: "/repo", path: "dir/a.txt", sides: .unstaged)
        compare.updatePath("/repo/dir/b.txt")
        #expect(compare.path == "dir/b.txt")
        #expect(compare.document.path == "/repo/dir/b.txt")
        compare.updatePath("/elsewhere/b.txt")
        #expect(compare.path == "dir/b.txt", "a path outside the repository is not this file")
        #expect(compare.matches(repository: GitDirectory("/repo"), path: "dir/b.txt", sides: .unstaged))
        #expect(!compare.matches(repository: GitDirectory("/repo"), path: "dir/b.txt", sides: .staged))
    }
}
