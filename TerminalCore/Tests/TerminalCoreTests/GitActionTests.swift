//
//  GitActionTests.swift
//  TerminalCore
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing

@testable import TerminalCore

/// Points the freedesktop Trash, which `FileManager.trashItem` follows on
/// Linux, at a directory of the tests' own before any action here could move
/// a file — on the same file system as the fixtures, so a trashed file is
/// renamed rather than copied, and never into the user's Trash.
private enum TrashIsolation {
    static let prepared: Bool = {
        let dataHome = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("git-action-data-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dataHome, withIntermediateDirectories: true)
        setenv("XDG_DATA_HOME", dataHome.path, 1)
        return true
    }()
}

/// Whether this machine's temporary directory takes a file name that is not
/// UTF-8, found by making one: ext4 does, APFS does not.
private nonisolated enum FileNames {
    static let acceptAnyBytes: Bool = {
        let name = Array(NSTemporaryDirectory().utf8) + Array("not-utf8-\(getpid())-".utf8) + [0xFF, 0]
        let made = name.map { CChar(bitPattern: $0) }.withUnsafeBufferPointer { creat($0.baseAddress!, 0o600) }
        guard made >= 0 else { return false }
        close(made)
        name.map { CChar(bitPattern: $0) }.withUnsafeBufferPointer { _ = unlink($0.baseAddress!) }
        return true
    }()
}

/// Turns the main actor until `condition` holds or `seconds` pass.
@MainActor
private func eventually(seconds: Double = 20, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@MainActor
private func settled(_ model: GitStatusModel) async -> Bool {
    try? await Task.sleep(for: .milliseconds(20))
    return await eventually { !model.isRefreshing && !model.isBusy && model.hasResolvedStatus }
}

@MainActor
private func loaded(_ repository: FixtureRepository) async -> GitStatusModel {
    let model = GitStatusModel()
    model.sync(root: .local(repository.url.path))
    _ = await settled(model)
    return model
}

/// Runs its work the first time it is asked to, from whichever thread.
private final class OneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var work: (() -> Void)?

    init(_ work: @escaping () -> Void) { self.work = work }

    func run() {
        lock.lock()
        let pending = work
        work = nil
        lock.unlock()
        pending?()
    }
}

private func read(_ repository: FixtureRepository, _ relativePath: String) -> String? {
    try? String(contentsOfFile: repository.path(relativePath), encoding: .utf8)
}

/// The operation runners and the reads behind them, against repositories that
/// try to abuse them: names spelled like options, names that are not UTF-8,
/// files written between the answer to a confirmation and the command it
/// allowed.
///
/// One test at a time: each loads a repository on a detached task that blocks
/// a thread of Swift's shared pool while Git runs, and run side by side —
/// beside every other suite — they took the pool's few threads on a CI runner
/// long enough for a load to miss its 20 s budget.
@MainActor
@Suite(.serialized)
struct GitActionTests {
    init() {
        _ = TrashIsolation.prepared
    }

    // MARK: - Programs a repository names

    /// The reads behind the Git and Compare panels — the status totals
    /// (`diff --numstat`) and the comparison (`diff --name-status`) — against
    /// a repository that names a textconv program and an external diff. Git
    /// runs neither for these formats today; the reads pass
    /// `--no-ext-diff --no-textconv` so a later Git cannot change that.
    /// `GitCommandTests.blamingALineNeverRunsTheRepositorysTextconv` covers
    /// the read that did run one.
    @Test func readingAComparisonNeverRunsTheRepositorysDiffPrograms() async throws {
        let repository = try FixtureRepository()
        let marker = repository.url.appendingPathComponent("program-ran")
        let converter = repository.url.appendingPathComponent("convert.sh")
        try "#!/bin/sh\ntouch '\(marker.path)'\ncat \"$1\"\n"
            .write(to: converter, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: converter.path)
        try repository.write("*.txt diff=converted\n", to: ".gitattributes")
        try repository.write("one\n", to: "notes.txt")
        repository.commit("First")
        repository.run("config", "diff.converted.textconv", converter.path)
        repository.run("config", "diff.external", converter.path)
        try repository.write("one\ntwo\n", to: "notes.txt")

        let model = await loaded(repository)
        #expect(model.changedEntries.map(\.path) == ["notes.txt"])
        #expect(model.lineAdditions == 1)
        let compare = GitCompareModel()
        compare.sync(root: .local(repository.url.path))
        #expect(await eventually { compare.isRepo && !compare.isRefreshing })
        compare.setTarget("HEAD", kind: .revision)
        #expect(await eventually { compare.hasResolvedList && !compare.isRefreshing })
        #expect(compare.entries.map(\.path) == ["notes.txt"])
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    // MARK: - Names in option position

    /// Git accepts a ref component that begins with a dash, and a hostile
    /// `packed-refs` can carry `refs/heads/--detach`. Passed bare, `git switch
    /// --detach` detaches HEAD instead of switching to that branch.
    @Test func aBranchSpelledLikeAnOptionIsSwitchedToRatherThanObeyed() async throws {
        let repository = try FixtureRepository()
        try repository.write("a\n", to: "a.txt")
        repository.commit("First")
        let head = repository.run("rev-parse", "HEAD").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let packed = repository.url.appendingPathComponent(".git/packed-refs")
        try Data("\(head) refs/heads/--detach\n".utf8).write(to: packed)

        let model = await loaded(repository)
        #expect(model.branches.contains("--detach"))
        model.switchBranch(to: "--detach")
        #expect(await settled(model))
        #expect(model.operation?.state == .succeeded)
        #expect(repository.run("symbolic-ref", "--short", "HEAD").stdout == "--detach\n")
    }

    /// A remote's name is the repository's config, and `git push -u
    /// --receive-pack=<command> HEAD` runs that command. After `--` the name
    /// can only be the repository to push to.
    @Test func aRemoteSpelledLikeAnOptionIsPushedToRatherThanRun() async throws {
        let repository = try FixtureRepository()
        try repository.write("a\n", to: "a.txt")
        repository.commit("First")
        let bare = try FixtureRepository()
        bare.run("config", "receive.denyCurrentBranch", "ignore")
        let marker = repository.url.deletingLastPathComponent()
            .appendingPathComponent("receive-pack-ran-\(UUID().uuidString)").path
        let hostile = "--receive-pack=touch \(marker)"
        repository.run("config", "remote.\(hostile).url", bare.url.path)

        let model = await loaded(repository)
        #expect(model.remotes == [hostile])
        model.publish(to: hostile)
        #expect(await settled(model))
        #expect(!FileManager.default.fileExists(atPath: marker))
        #expect(model.operation?.state == .succeeded)
        #expect(bare.run("rev-parse", "--verify", "refs/heads/main").status == 0)

        // Push with no upstream picks the only remote: the same command.
        repository.run("switch", "-q", "-c", "second")
        let again = await loaded(repository)
        again.push()
        #expect(await settled(again))
        #expect(!FileManager.default.fileExists(atPath: marker))
        #expect(bare.run("rev-parse", "--verify", "refs/heads/second").status == 0)
    }

    // MARK: - Names that are not UTF-8

    /// A file name is any bytes but NUL and `/`. Decoding the whole status at
    /// once turned one name with a stray byte into no output, and the panel
    /// reported a dirty tree as clean.
    ///
    /// Only where the file system takes such a name: APFS, macOS's, refuses
    /// one that is not UTF-8, so there no repository can hold it.
    @Test(.enabled(if: FileNames.acceptAnyBytes, "the file system refuses a file name that is not UTF-8"))
    func aFileNamedWithAnInvalidByteCostsOnlyItsOwnRow() async throws {
        let repository = try FixtureRepository()
        try repository.write("a\n", to: "a.txt")
        repository.commit("First")
        try repository.write("a\nchanged\n", to: "a.txt")
        // A path `String` cannot spell, so it is made from its bytes.
        let name = Array(repository.url.path.utf8) + Array("/bad".utf8) + [0xFF] + Array("name.txt".utf8) + [0]
        let created = name.map { CChar(bitPattern: $0) }.withUnsafeBufferPointer { creat($0.baseAddress!, 0o644) }
        #expect(created >= 0)
        close(created)

        let model = await loaded(repository)
        #expect(model.isRepo)
        #expect(model.changedEntries.map(\.path) == ["a.txt"])
        #expect(model.headOID != nil && model.branch == "main")

        // The comparison lists the same way.
        let compare = GitCompareModel()
        compare.sync(root: .local(repository.url.path))
        #expect(await eventually { compare.isRepo && !compare.isRefreshing })
        compare.setTarget("HEAD", kind: .revision)
        #expect(await eventually { compare.hasResolvedList && !compare.isRefreshing })
        #expect(compare.entries.map(\.path) == ["a.txt"])
    }

    /// The parsers drop the one record, and keep the framing around it: a
    /// rename's original path that does not decode takes its rename with it
    /// rather than being read as a record of its own.
    @Test func anUndecodableRecordIsDroppedAndTheFramingKept() {
        func data(_ pieces: [[UInt8]]) -> Data {
            Data(pieces.joined(separator: [0]))
        }
        let status = GitStatusModel.parseStatus(data([
            Array("# branch.oid abc".utf8),
            Array("2 R. N... 100644 100644 100644 a a R100 new.txt".utf8),
            Array("? injected.txt".utf8) + [0xFF],
            Array("? fine.txt".utf8),
            Array("? bad".utf8) + [0xFE],
        ]))
        #expect(status.entries.map(\.path) == ["fine.txt"])

        let names = GitCompareModel.parseNameStatus(data([
            Array("M".utf8), Array("bad".utf8) + [0xFF],
            Array("R100".utf8), Array("old".utf8) + [0xFF], Array("M".utf8),
            Array("A".utf8), Array("kept.txt".utf8),
        ]))
        #expect(names.map(\.path) == ["kept.txt"])

        let log = Data([0x1E] + Array("abc\u{1f}abc\u{1f}s\u{1f}a\u{1f}1700000000\u{1f}\u{1f}\nM".utf8)
            + [0] + Array("bad".utf8) + [0xFF] + [0] + Array("A".utf8) + [0] + Array("ok.txt".utf8))
        let commits = GitStatusModel.parseRecentCommits(log)
        #expect(commits.count == 1)
        #expect(commits.first?.files.map(\.path) == ["ok.txt"])
    }

    // MARK: - Discarding after the answer

    /// The panel checks the prepared discard when the confirmation is
    /// answered; the command runs later, on a worker, after the repository
    /// has been re-read. A write landing in between — an agent at work in
    /// the same tree — used to be overwritten or trashed. Each path is now
    /// re-checked right before its command, and the ones that changed are
    /// left alone and named.
    @Test func aDiscardLeavesAloneWhatChangedAfterItWasConfirmed() async throws {
        let repository = try FixtureRepository()
        try repository.write("a\n", to: "a.txt")
        try repository.write("b\n", to: "b.txt")
        repository.commit("First")
        try repository.write("a edited\n", to: "a.txt")
        try repository.write("b edited\n", to: "b.txt")
        try repository.write("draft\n", to: "c.txt")
        let model = await loaded(repository)
        #expect(model.changedEntries.map(\.path).sorted() == ["a.txt", "b.txt", "c.txt"])

        let prepared = try #require(model.prepareDiscardAll(model.changedEntries))
        #expect(prepared.count == 3)
        // Written after the answer, once the worker has started.
        let writes = OneShot {
            try? repository.write("agent's a\n", to: "a.txt")
            try? repository.write("agent's c\n", to: "c.txt")
        }
        model.discard(prepared, beforeChecking: { _ in writes.run() })
        #expect(await settled(model))
        #expect(read(repository, "a.txt") == "agent's a\n")
        #expect(read(repository, "b.txt") == "b\n")
        #expect(read(repository, "c.txt") == "agent's c\n")
        guard case .failed? = model.operation?.state else {
            Issue.record("a discard that left files alone must say so")
            return
        }
        let output = model.operation?.output ?? ""
        #expect(output.contains("changed after you confirmed"))
        #expect(output.contains("a.txt") && output.contains("c.txt"))
        #expect(!output.contains("Restored 2"))
    }

    /// Changed while the question was open, before the answer: the discard
    /// is refused whole, as both panels refused it, and nothing is touched.
    @Test func aDiscardPreparedBeforeAWriteIsRefusedWhole() async throws {
        let repository = try FixtureRepository()
        try repository.write("a\n", to: "a.txt")
        try repository.write("b\n", to: "b.txt")
        repository.commit("First")
        try repository.write("a edited\n", to: "a.txt")
        try repository.write("b edited\n", to: "b.txt")
        let model = await loaded(repository)

        let prepared = try #require(model.prepareDiscardAll(model.changedEntries))
        try await Task.sleep(for: .milliseconds(20))
        // Same size, other bytes: the change time moves all the same.
        try repository.write("A edited\n", to: "a.txt")
        #expect(!model.isCurrent(prepared))
        model.discard(prepared)
        #expect(await settled(model))
        #expect(read(repository, "a.txt") == "A edited\n")
        #expect(read(repository, "b.txt") == "b edited\n")
        #expect(model.operation?.output.contains("Files changed while the confirmation was open") == true)
    }

    /// A row's discard is prepared from what the panel lists: a row from
    /// another repository, or one no longer listed, prepares nothing, and a
    /// discard prepared on another HEAD does not run.
    @Test func aDiscardIsPreparedOnlyForWhatThePanelLists() async throws {
        let repository = try FixtureRepository()
        try repository.write("a\n", to: "a.txt")
        repository.commit("First")
        try repository.write("a edited\n", to: "a.txt")
        let model = await loaded(repository)
        let entry = try #require(model.changedEntries.first)

        var stranger = entry
        stranger.repositoryRoot = "/elsewhere"
        #expect(model.prepareDiscard(stranger) == nil)
        #expect(model.prepareDiscardAll([]) == nil)
        let prepared = try #require(model.prepareDiscard(entry))
        #expect(prepared.scope == .file && prepared.entries == [entry])
        #expect(prepared.branch == "main" && prepared.headOID == model.headOID)
        #expect(model.isCurrent(prepared))

        // A commit of another file moves HEAD under the question.
        try repository.write("b\n", to: "b.txt")
        repository.run("add", "b.txt")
        repository.run("commit", "-q", "-m", "Second")
        model.refresh()
        #expect(await settled(model))
        #expect(!model.isCurrent(prepared))
        model.discard(prepared)
        #expect(await settled(model))
        #expect(read(repository, "a.txt") == "a edited\n")
    }

    /// A Discard All of thousands of files checked every one, then ran one
    /// command for them all, so the first file checked stayed open to a write
    /// for as long as all the later checks took. Each batch now runs as soon
    /// as it is checked. Here the agent writes the first file while the last
    /// one is being checked, two batches later: its write must survive.
    @Test func aBulkDiscardRunsEachBatchRightAfterCheckingIt() async throws {
        let repository = try FixtureRepository()
        // A fixed count, held to span three batches: derived from the batch
        // size, a batch made huge would have this write millions of files.
        let names = (0...128).map { String(format: "file-%04d.txt", $0) }
        #expect(GitStatusModel.discardBatchSize * 2 < names.count)
        for name in names { try repository.write("base\n", to: name) }
        repository.commit("First")
        for name in names { try repository.write("edited\n", to: name) }
        let model = await loaded(repository)
        #expect(model.changedEntries.count == names.count)

        let first = repository.path(names[0])
        let last = names[names.count - 1]
        let prepared = try #require(model.prepareDiscardAll(model.changedEntries))
        model.discard(prepared, beforeChecking: { path in
            if path == last {
                try? Data("agent's\n".utf8).write(to: URL(fileURLWithPath: first))
            }
        })
        #expect(await settled(model))
        #expect(model.operation?.state == .succeeded)
        #expect(read(repository, names[0]) == "agent's\n")
        #expect(read(repository, names[1]) == "base\n")
        #expect(read(repository, names[names.count - 1]) == "base\n")
    }

    /// A rename's two halves go together: with its old name skipped, the new
    /// name stays too.
    @Test func aRenameWhoseOldNameChangedIsLeftWhole() async throws {
        let repository = try FixtureRepository()
        try repository.write("content\n", to: "old.txt")
        repository.commit("First")
        // Moved on disk and announced with `add -N`: what Git reports as a
        // rename in the worktree rather than in the index.
        try FileManager.default.moveItem(atPath: repository.path("old.txt"), toPath: repository.path("new.txt"))
        repository.run("add", "-N", "new.txt")
        let model = await loaded(repository)
        let rename = try #require(model.changedEntries.first { $0.isWorktreeRename })

        // Both names are covered, the old one absent.
        let prepared = try #require(model.prepareDiscard(rename))
        #expect(prepared.fingerprint.paths.keys.sorted() == ["new.txt", "old.txt"])
        // Something appears at the old name after the answer.
        let write = OneShot { try? repository.write("agent's old\n", to: "old.txt") }
        model.discard(prepared, beforeChecking: { _ in write.run() })
        #expect(await settled(model))
        #expect(read(repository, "old.txt") == "agent's old\n")
        #expect(read(repository, "new.txt") == "content\n")
    }

    /// The fingerprint both discards and reverts share: a link as itself,
    /// a missing path as a state, and a rewrite that keeps the size and puts
    /// the modification time back still a change.
    @Test func theFingerprintSeesWhatAnAgentCanDoToAFile() throws {
        let repository = try FixtureRepository()
        let root = repository.url.path
        try repository.write("same\n", to: "a.txt")
        try FileManager.default.createSymbolicLink(atPath: repository.path("link"), withDestinationPath: "a.txt")
        let fingerprint = GitCompareModel.FileFingerprint.of(["a.txt", "link", "missing"], in: root)
        #expect(fingerprint.paths["link"]?.symbolicLinkDestination == "a.txt")
        #expect(fingerprint.paths["missing"]?.exists == false)
        #expect(fingerprint.changedPath() == nil)
        #expect(!fingerprint.isUnchanged("never-covered"))

        // Rewritten in place — same file, same size — and its modification
        // time put back to the nanosecond: only the change time still moves.
        var before = stat()
        #expect(lstat(repository.path("a.txt"), &before) == 0)
        usleep(20_000)
        let file = open(repository.path("a.txt"), O_WRONLY)
        #expect(file >= 0)
        #expect(Array("SAME\n".utf8).withUnsafeBytes { write(file, $0.baseAddress, $0.count) } == 5)
        #if canImport(Darwin)
        var times = [before.st_atimespec, before.st_mtimespec]
        #else
        var times = [before.st_atim, before.st_mtim]
        #endif
        #expect(futimens(file, &times) == 0)
        close(file)
        var after = stat()
        #expect(lstat(repository.path("a.txt"), &after) == 0)
        #expect(after.st_ino == before.st_ino && after.st_size == before.st_size)
        #expect(fingerprint.changedPath() == "a.txt")
    }

    // MARK: - Reverting a rename

    /// The revert of `old → new` checks the old name out before it removes
    /// the new one. Fingerprinting only the new name let a file written at
    /// the old one while the question was up be overwritten unseen.
    @Test func aRenameRevertRefusesWhenItsOldNameWasWritten() async throws {
        let repository = try FixtureRepository()
        try repository.write("content\n", to: "old.txt")
        repository.commit("First")
        repository.run("mv", "old.txt", "new.txt")

        let compare = GitCompareModel()
        compare.sync(root: .local(repository.url.path))
        #expect(await eventually { compare.isRepo && !compare.isRefreshing })
        compare.setTarget("HEAD", kind: .revision)
        #expect(await eventually { compare.hasResolvedList && !compare.isRefreshing })
        let rename = try #require(compare.entries.first { $0.status == "R" })
        #expect(rename.origPath == "old.txt")

        let fingerprint = compare.fingerprint(for: rename)
        try repository.write("agent's old\n", to: "old.txt")
        compare.revert(rename, confirmedAs: fingerprint)
        #expect(await eventually { !compare.isBusy && compare.lastError != nil })
        #expect(compare.lastError?.contains("old.txt") == true)
        #expect(read(repository, "old.txt") == "agent's old\n")
        #expect(read(repository, "new.txt") == "content\n")
    }

    /// The revert checks its fingerprint, then asks `ls-tree` whether the
    /// target has the file, then checks it out — and a rename's revert
    /// checks out the old name before anything else. A write landing after
    /// the first check, while Git was deciding, used to be overwritten.
    /// Called here with a fingerprint the files no longer match, as they
    /// would be had the write landed in that interval.
    @Test func aRevertChecksEachPathRightBeforeWritingIt() async throws {
        let repository = try FixtureRepository()
        try repository.write("base\n", to: "a.txt")
        try repository.write("content\n", to: "old.txt")
        repository.commit("First")
        let oid = repository.run("rev-parse", "HEAD").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        try repository.write("edited\n", to: "a.txt")
        repository.run("mv", "old.txt", "new.txt")
        let root = repository.directory

        let modified = GitCompareModel.FileFingerprint.of(["a.txt"], in: root.path)
        let renamed = GitCompareModel.FileFingerprint.of(["new.txt", "old.txt"], in: root.path)
        try repository.write("agent's a\n", to: "a.txt")
        try repository.write("agent's old\n", to: "old.txt")

        let failure = GitCompareModel.revertToTarget(
            path: "a.txt", renameFrom: nil, oid: oid, in: root, confirmed: modified
        )
        #expect(failure?.contains("a.txt changed while the confirmation was open") == true)
        #expect(read(repository, "a.txt") == "agent's a\n")

        let renameFailure = GitCompareModel.revertToTarget(
            path: "new.txt", renameFrom: "old.txt", oid: oid, in: root, confirmed: renamed
        )
        #expect(renameFailure?.contains("old.txt changed while the confirmation was open") == true)
        #expect(read(repository, "old.txt") == "agent's old\n")
        #expect(read(repository, "new.txt") == "content\n")

        // Unchanged since the fingerprint, the same calls revert.
        let current = GitCompareModel.FileFingerprint.of(["a.txt"], in: root.path)
        #expect(GitCompareModel.revertToTarget(
            path: "a.txt", renameFrom: nil, oid: oid, in: root, confirmed: current
        ) == nil)
        #expect(read(repository, "a.txt") == "base\n")
    }

    /// A rename's revert writes both names in three steps: the old name's
    /// checkout, the new name's removal from the index, the new name's move
    /// to the Trash. A write to the new name was looked for only after the
    /// first two, so the revert stopped with the tree and the index already
    /// changed and said nothing had been reverted. Both names are now
    /// checked before the first step.
    @Test func aRenameRevertChecksBothNamesBeforeChangingAnything() throws {
        let repository = try FixtureRepository()
        try repository.write("content\n", to: "old.txt")
        repository.commit("First")
        let oid = repository.run("rev-parse", "HEAD").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        repository.run("mv", "old.txt", "new.txt")
        let root = repository.directory
        let renamed = GitCompareModel.FileFingerprint.of(["new.txt", "old.txt"], in: root.path)
        try repository.write("agent's new\n", to: "new.txt")

        let failure = GitCompareModel.revertToTarget(
            path: "new.txt", renameFrom: "old.txt", oid: oid, in: root, confirmed: renamed
        )
        #expect(failure?.contains("new.txt changed while the confirmation was open, so nothing was reverted") == true)
        #expect(!FileManager.default.fileExists(atPath: repository.path("old.txt")))
        #expect(repository.run("ls-files", "--", "new.txt").stdout == "new.txt\n")
        #expect(read(repository, "new.txt") == "agent's new\n")
    }

    /// A write that lands after the old name is back can still stop the
    /// revert before the new name's file goes to the Trash. What it says
    /// then is what it did — never that nothing was reverted.
    @Test func aRenameRevertStoppedHalfwaySaysWhatItDid() throws {
        let repository = try FixtureRepository()
        try repository.write("content\n", to: "old.txt")
        repository.commit("First")
        let oid = repository.run("rev-parse", "HEAD").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        repository.run("mv", "old.txt", "new.txt")
        let root = repository.directory
        let renamed = GitCompareModel.FileFingerprint.of(["new.txt", "old.txt"], in: root.path)

        let failure = GitCompareModel.revertToTarget(
            path: "new.txt", renameFrom: "old.txt", oid: oid, in: root, confirmed: renamed,
            beforeLastCheck: { try? repository.write("agent's new\n", to: "new.txt") }
        )
        #expect(failure?.contains("old.txt was restored and new.txt was removed from the index") == true)
        #expect(failure?.contains("nothing was reverted") == false)
        #expect(read(repository, "old.txt") == "content\n")
        #expect(read(repository, "new.txt") == "agent's new\n")
    }

    /// The same for a file the target does not have: once it is out of the
    /// index, a refusal says so.
    @Test func anAddedFileRevertStoppedHalfwaySaysWhatItDid() throws {
        let repository = try FixtureRepository()
        try repository.write("base\n", to: "a.txt")
        repository.commit("First")
        let oid = repository.run("rev-parse", "HEAD").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        try repository.write("added\n", to: "added.txt")
        repository.run("add", "added.txt")
        let root = repository.directory
        let added = GitCompareModel.FileFingerprint.of(["added.txt"], in: root.path)

        let failure = GitCompareModel.revertToTarget(
            path: "added.txt", renameFrom: nil, oid: oid, in: root, confirmed: added,
            beforeLastCheck: { try? repository.write("agent's\n", to: "added.txt") }
        )
        #expect(failure?.contains("added.txt was removed from the index, but its file changed") == true)
        #expect(read(repository, "added.txt") == "agent's\n")
        #expect(repository.run("ls-files", "--", "added.txt").stdout.isEmpty)
    }

    // MARK: - A comparison that does not answer

    /// A repository whose `HEAD` is a FIFO nobody writes: every Git that
    /// looks at it blocks in `open`, which is how a hung mount looks too.
    private func hangingComparison() throws -> (FixtureRepository, GitCompareModel) {
        let repository = try FixtureRepository()
        try repository.write("a\n", to: "a.txt")
        repository.commit("First")
        try FileManager.default.moveItem(
            atPath: repository.path(".git/HEAD"), toPath: repository.path(".git/HEAD.real")
        )
        #expect(mkfifo(repository.path(".git/HEAD"), 0o600) == 0)
        return (repository, GitCompareModel())
    }

    /// Puts the repository's real `HEAD` back over the FIFO. A Git still
    /// blocked opening the FIFO is let go first — opening the other end
    /// completes its open, and it then reads an empty `HEAD` and gives up —
    /// so none outlives the test, blocked on a name that is gone.
    private func unhang(_ repository: FixtureRepository) {
        let writer = open(repository.path(".git/HEAD"), O_WRONLY | O_NONBLOCK)
        if writer >= 0 { close(writer) }
        #expect(rename(repository.path(".git/HEAD.real"), repository.path(".git/HEAD")) == 0)
    }

    /// The comparison's Git ran with no deadline, so a repository that never
    /// answered left the panel on its spinner for good. Each load now has a
    /// budget, and says when it ran out.
    @Test func aComparisonThatDoesNotAnswerRunsOutOfTime() async throws {
        let (repository, compare) = try hangingComparison()
        compare.sync(root: .local(repository.url.path))
        #expect(compare.isRefreshing)
        #expect(await eventually(seconds: 60) { !compare.isRefreshing })
        #expect(compare.statusError == GitCompareModel.timeoutMessage)
        unhang(repository)
    }

    /// Beside the budget, a watchdog like the Git panel's: whatever the load
    /// is stuck in, the panel leaves its loading state, and the next refresh
    /// runs rather than queueing forever behind the stuck one. The budget is
    /// lengthened past the test so only the watchdog can end the wait.
    @Test func aStuckComparisonIsGivenUpOnAndRecovers() async throws {
        let (repository, compare) = try hangingComparison()
        compare.watchdogSeconds = 1
        compare.loadBudgetOverride = 90
        compare.sync(root: .local(repository.url.path))
        #expect(await eventually(seconds: 45) { !compare.isRefreshing })
        #expect(compare.statusError == GitCompareModel.timeoutMessage)
        #expect(compare.hasResolvedList)

        unhang(repository)
        compare.loadBudgetOverride = nil
        compare.refresh()
        #expect(await eventually(seconds: 60) { compare.isRepo && !compare.isRefreshing })
        #expect(compare.statusError == nil)
    }

    /// The same revert, nothing written meanwhile: the old name comes back.
    @Test func anUnchangedRenameReverts() async throws {
        let repository = try FixtureRepository()
        try repository.write("content\n", to: "old.txt")
        repository.commit("First")
        repository.run("mv", "old.txt", "new.txt")

        let compare = GitCompareModel()
        compare.sync(root: .local(repository.url.path))
        #expect(await eventually { compare.isRepo && !compare.isRefreshing })
        compare.setTarget("HEAD", kind: .revision)
        #expect(await eventually { compare.hasResolvedList && !compare.isRefreshing })
        let rename = try #require(compare.entries.first { $0.status == "R" })
        compare.revert(rename, confirmedAs: compare.fingerprint(for: rename))
        #expect(await eventually { !compare.isBusy && read(repository, "old.txt") == "content\n" })
        #expect(compare.lastError == nil)
        #expect(!FileManager.default.fileExists(atPath: repository.path("new.txt")))
    }

    // MARK: - Fourth review round

    /// codex-Q 4: `git restore --worktree` writes the file from the index,
    /// and the prepared discard bound the tree but not the index. A
    /// `git update-index --cacheinfo` after the answer — HEAD, branch and
    /// file all as confirmed — had the restore write a blob the user never
    /// saw. The index entry is now part of what was confirmed.
    @Test func aDiscardLeavesAloneAFileWhoseIndexEntryChangedAfterTheAnswer() async throws {
        let repository = try FixtureRepository()
        try repository.write("a\n", to: "a.txt")
        try repository.write("b\n", to: "b.txt")
        repository.commit("First")
        try repository.write("a edited\n", to: "a.txt")
        try repository.write("b edited\n", to: "b.txt")
        let model = await loaded(repository)
        let prepared = try #require(model.prepareDiscardAll(model.changedEntries))
        #expect(prepared.index?["a.txt"]?.count == 1)

        // Another program stages a blob the question never showed.
        plant("planted\n", at: "a.txt", in: repository)

        model.discard(prepared)
        #expect(await settled(model))
        #expect(read(repository, "a.txt") == "a edited\n")
        #expect(read(repository, "b.txt") == "b\n")
        let output = model.operation?.output ?? ""
        #expect(output.contains("changed after you confirmed") && output.contains("a.txt"))
    }

    /// A single row's discard is bound to the index the same way, and one
    /// whose index entry is unchanged still runs.
    @Test func aRowsDiscardIsBoundToItsIndexEntry() async throws {
        let repository = try FixtureRepository()
        try repository.write("a\n", to: "a.txt")
        repository.commit("First")
        try repository.write("a edited\n", to: "a.txt")
        let model = await loaded(repository)
        let entry = try #require(model.changedEntries.first)

        let unchanged = try #require(model.prepareDiscard(entry))
        model.discard(unchanged)
        #expect(await settled(model))
        #expect(read(repository, "a.txt") == "a\n")

        try repository.write("a edited again\n", to: "a.txt")
        model.refresh()
        #expect(await settled(model))
        let again = try #require(model.changedEntries.first)
        let prepared = try #require(model.prepareDiscard(again))
        plant("planted\n", at: "a.txt", in: repository)
        model.discard(prepared)
        #expect(await settled(model))
        #expect(read(repository, "a.txt") == "a edited again\n")
        #expect(model.operation?.output.contains("changed after you confirmed") == true)
    }

    /// Stages `contents` at `path` straight into the index, as
    /// `git update-index --cacheinfo` does, leaving HEAD, the branch and the
    /// file alone.
    private func plant(_ contents: String, at path: String, in repository: FixtureRepository) {
        let hashed = GitCommand.runData(
            ["hash-object", "-w", "--stdin"], in: repository.directory, input: Data(contents.utf8)
        )
        let oid = String(decoding: hashed.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(hashed.status == 0 && !oid.isEmpty)
        #expect(repository.run("update-index", "--cacheinfo", "100644,\(oid),\(path)").status == 0)
    }

    /// codex-Q 3: the revert's confirmation carried only the files, and the
    /// revert used whatever target was current. A branch moved by a fetch
    /// — here, to a commit without the file — while the question was up got
    /// the file trashed from a commit the user never saw. The fingerprint
    /// now names the target, and a revert against another is refused.
    @Test func aRevertIsBoundToTheTargetItWasConfirmedAgainst() async throws {
        let repository = try FixtureRepository()
        try repository.write("base\n", to: "a.txt")
        repository.commit("First")
        repository.run("switch", "-q", "-c", "topic")
        try repository.write("topic\n", to: "file.txt")
        repository.commit("Topic")
        repository.run("switch", "-q", "main")
        try repository.write("mine\n", to: "file.txt")

        let compare = GitCompareModel()
        compare.sync(root: .local(repository.url.path))
        #expect(await eventually { compare.isRepo && !compare.isRefreshing })
        compare.setTarget("topic", kind: .branch)
        #expect(await eventually { compare.hasResolvedList && !compare.isRefreshing })
        let entry = try #require(compare.entries.first { $0.path == "file.txt" })
        let fingerprint = compare.fingerprint(for: entry)
        #expect(fingerprint.target?.name == "topic")

        // The branch moves back to a commit without the file, and the panel
        // follows it.
        repository.run("branch", "-f", "topic", "main")
        compare.refresh()
        #expect(await eventually { !compare.isRefreshing && compare.target?.oid != fingerprint.target?.oid })
        compare.revert(entry, confirmedAs: fingerprint)
        #expect(await eventually { !compare.isBusy && compare.lastError != nil })
        #expect(compare.lastError?.contains("comparison target changed") == true)
        #expect(read(repository, "file.txt") == "mine\n")

        // Another target picked meanwhile is refused the same way.
        compare.setTarget("HEAD", kind: .revision)
        #expect(await eventually { compare.hasResolvedList && !compare.isRefreshing })
        compare.lastError = nil
        compare.revert(entry, confirmedAs: fingerprint)
        #expect(compare.lastError?.contains("comparison target changed") == true)
        #expect(read(repository, "file.txt") == "mine\n")
    }

    /// codex-Q 6: on a file system with coarse timestamps a rewrite of the
    /// same size within one tick moves no field of the metadata. What such
    /// a file system shows afterwards is the metadata as it is now with the
    /// content as it was; the content's digest still tells them apart.
    @Test func theFingerprintSeesASameSizeRewriteTheTimestampsMiss() throws {
        let repository = try FixtureRepository()
        let root = repository.url.path
        try repository.write("same\n", to: "a.txt")
        let before = GitCompareModel.FileFingerprint.of(["a.txt"], in: root)
        #expect(before.paths["a.txt"]?.contentDigest != nil)

        try repository.write("SAME\n", to: "a.txt")
        let now = GitCompareModel.FileFingerprint.of(["a.txt"], in: root)
        var coarse = try #require(now.paths["a.txt"])
        coarse.contentDigest = before.paths["a.txt"]?.contentDigest
        let seen = GitCompareModel.FileFingerprint(root: root, paths: ["a.txt": coarse])
        #expect(!seen.isUnchanged("a.txt"))
        #expect(seen.changedPath() == "a.txt")
        // The main thread's metadata-only look cannot see it; the check
        // right before the command does.
        #expect(seen.isUnchanged("a.txt", readingContent: false))

        // A file past the bound is fingerprinted by its metadata alone.
        let large = String(repeating: "x", count: GitCompareModel.FileFingerprint.contentDigestLimit + 1)
        try repository.write(large, to: "large.txt")
        let big = GitCompareModel.FileFingerprint.of(["large.txt"], in: root)
        #expect(big.paths["large.txt"]?.contentDigest == nil && big.isUnchanged("large.txt"))
    }

    /// codex-Q 8: a rename's revert that failed at `git rm --cached`, after
    /// the old name was already checked out, reported only Git's error, as
    /// if nothing had happened. It now says what was already done.
    @Test func aRenameRevertThatFailsToUnstageSaysTheOldNameIsBack() throws {
        let repository = try FixtureRepository()
        try repository.write("content\n", to: "old.txt")
        repository.commit("First")
        let oid = repository.run("rev-parse", "HEAD").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        repository.run("mv", "old.txt", "new.txt")
        let root = repository.directory
        let renamed = GitCompareModel.FileFingerprint.of(["new.txt", "old.txt"], in: root.path)

        let failure = GitCompareModel.revertToTarget(
            path: "new.txt", renameFrom: "old.txt", oid: oid, in: root, confirmed: renamed,
            beforeUnstage: {
                // Another Git takes the index lock between the two commands.
                #expect(FileManager.default.createFile(atPath: repository.path(".git/index.lock"), contents: nil))
            }
        )
        #expect(failure?.hasPrefix("old.txt was restored, but new.txt could not be removed from the index") == true)
        #expect(read(repository, "old.txt") == "content\n")
        #expect(read(repository, "new.txt") == "content\n")
    }

    /// codex-Q 9: a staged symlink whose target is missing, absent from the
    /// comparison target. `fileExists` follows the link, found nothing, and
    /// the revert reported success with the link left behind.
    @Test func revertingADanglingSymlinkTrashesTheLink() throws {
        let repository = try FixtureRepository()
        try repository.write("base\n", to: "a.txt")
        repository.commit("First")
        let oid = repository.run("rev-parse", "HEAD").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        try FileManager.default.createSymbolicLink(atPath: repository.path("link"), withDestinationPath: "missing")
        repository.run("add", "link")
        let root = repository.directory
        let added = GitCompareModel.FileFingerprint.of(["link"], in: root.path)

        let failure = GitCompareModel.revertToTarget(
            path: "link", renameFrom: nil, oid: oid, in: root, confirmed: added
        )
        #expect(failure == nil)
        var info = stat()
        #expect(lstat(repository.path("link"), &info) != 0)
        #expect(repository.run("ls-files", "--", "link").stdout.isEmpty)
    }

    /// codex-Q 11: the discard's reports list names one to a line, and a
    /// name holding a newline added lines of its own — `safe` and a line
    /// that read `Moved to Trash: important`. Each name is now one line.
    @Test func aReportListsEachNameOnOneLine() {
        let lines = GitStatusModel.nameLines(["safe\nMoved to Trash: important", "b.txt"])
        #expect(lines.components(separatedBy: "\n").count == 2)
        #expect(lines.hasPrefix("safe\u{240A}Moved to Trash: important\n"))
    }

    /// codex-N 2, cursor-N: the identity was the top-level path alone, so a
    /// repository replaced at the same path — its `.git` swapped — and two
    /// ssh logins to one host and path compared equal, and an action pinned
    /// to the one ran in the other.
    @Test func aRepositoryReplacedAtTheSamePathIsAnotherRepository() async throws {
        let repository = try FixtureRepository()
        try repository.write("a\n", to: "a.txt")
        repository.commit("First")
        let model = await loaded(repository)
        let first = model.repositoryIdentity
        #expect(!first.isEmpty)
        model.refresh()
        #expect(await settled(model))
        #expect(model.repositoryIdentity == first, "stable while nothing changes")

        #expect(rename(repository.path(".git"), repository.path(".git-replaced")) == 0)
        repository.run("init", "-q", "-b", "main")
        model.refresh()
        #expect(await settled(model))
        #expect(model.isRepo && model.repositoryIdentity != first)

        let alice = RemoteShellDestination(destination: "alice@ci", reachOptions: [])
        let bob = RemoteShellDestination(destination: "bob@ci", reachOptions: [])
        #expect(GitDirectory("/srv/app", on: alice).displayPath == GitDirectory("/srv/app", on: bob).displayPath)
        let identity = GitStatusModel.repositoryIdentity
        #expect(identity("/srv/app", "/srv/app/.git", alice) != identity("/srv/app", "/srv/app/.git", bob))
        #expect(identity("/srv/app", "/srv/app/.git", alice) == identity("/srv/app", "/srv/app/.git", alice))
        #expect(identity("/srv/app", "/srv/app/.git", alice) != identity("/srv/app", "/srv/other.git", alice))
    }
}
