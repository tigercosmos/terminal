//
//  CompareLineCounts.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
import TerminalCore

/// Lines added and removed in one file between the target and the working
/// tree: what each row shows as `+12 −3`.
///
/// macOS's Compare rows show only the status letter; the Git panel's rows on
/// both platforms show counts, and a comparison against an older branch is
/// exactly where "how much changed here" decides what to open first. So the
/// counts are this port's addition, read the way the comparison itself is
/// read — target → working tree, `git diff` with the same arguments the
/// model lists files with — so the two can never describe different
/// comparisons.
nonisolated struct CompareLineCounts: Equatable, Sendable {
    var added: Int
    var removed: Int
}

/// What a row knows about its counts.
nonisolated enum CompareCountsValue: Equatable, Sendable {
    case lines(CompareLineCounts)
    /// Git calls it binary (`-` in numstat) or it holds a NUL byte.
    case binary
}

nonisolated enum CompareLineCountLoader {
    /// Untracked files are counted by reading them, as `git diff --no-index`
    /// would count them against nothing. Bounded so a tree full of large
    /// new files costs a bounded read: each file up to 1 MiB, the first
    /// 2,000 untracked files, 64 MiB in all. A file past a bound shows no
    /// count, which is a lack of information, never a wrong number.
    static let untrackedFileLimit = 1 << 20
    static let untrackedCountLimit = 2_000
    static let untrackedTotalLimit = 64 << 20
    /// `git diff --numstat` over the whole comparison: bounded in time, so a
    /// huge history cannot keep a background thread forever.
    static let gitTimeout: TimeInterval = 30

    /// Counts for every changed file the comparison against `oid` lists,
    /// keyed by repository-relative path. Paths missing from the result have
    /// no count to show.
    static func load(
        against oid: String, untracked: [String], in root: GitDirectory, cancellation: CompareCancellation?
    ) -> [String: CompareCountsValue] {
        // The model's own listing arguments (`--no-ext-diff --no-textconv
        // --name-status -z --end-of-options <oid>`) with numstat: the same
        // diff, renames detected the same way, so a rename's counts land on
        // its new path — and never a program the repository names.
        let run = GitCommand.runData(
            ["diff", "--no-ext-diff", "--no-textconv", "--numstat", "-z", "--end-of-options", oid],
            in: root, timeout: gitTimeout
        )
        var counts = run.status == 0 ? parseNumstat(run.stdout) : [:]
        guard root.remote == nil else { return counts }

        var budget = untrackedTotalLimit
        for path in untracked.prefix(untrackedCountLimit) where counts[path] == nil {
            if cancellation?.isCancelled == true { break }
            guard let value = countLines(atPath: root.appending(path), budget: &budget) else { continue }
            counts[path] = value
        }
        return counts
    }

    /// Parses `git diff --numstat -z`: `added TAB removed TAB path NUL`, or
    /// for a rename or copy `added TAB removed TAB NUL old NUL new NUL`; a
    /// binary file has `-` for both numbers. NUL-delimited, so a path holding
    /// a tab, a newline or a quote arrives intact.
    static func parseNumstat(_ output: String) -> [String: CompareCountsValue] {
        parseNumstat(Data(output.utf8))
    }

    /// Each field decoded on its own, as the model lists the files: a path
    /// that is not UTF-8 has no row to land on, and costs only its own count.
    static func parseNumstat(_ output: Data) -> [String: CompareCountsValue] {
        let decoded = GitCommand.records(output)
        let fields = decoded.map(\.text)
        var counts: [String: CompareCountsValue] = [:]
        var index = 0
        while index < fields.count {
            let field = fields[index]
            let isExact = decoded[index].isExact
            index += 1
            let parts = field.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            let path: String
            if parts[2].isEmpty {
                // A rename or copy: the old path, then the new one.
                guard index + 1 < fields.count else { break }
                let new = decoded[index + 1].exact
                index += 2
                guard let new else { continue }
                path = new
            } else {
                guard isExact else { continue }
                path = String(parts[2])
            }
            if parts[0] == "-" || parts[1] == "-" {
                counts[path] = .binary
            } else if let added = Int(parts[0]), let removed = Int(parts[1]) {
                counts[path] = .lines(CompareLineCounts(added: added, removed: removed))
            }
        }
        return counts
    }

    /// Lines in a regular file not over `untrackedFileLimit`, counted as Git
    /// counts them (a last line without a newline still counts); nil for
    /// anything else — a symlink, a directory, a FIFO or a device, a file too
    /// large or past the total budget, one that cannot be read.
    ///
    /// Only a regular file is ever read, decided by the file itself rather
    /// than by its name: `lstat` refuses a symlink (an untracked link to a
    /// key file would otherwise have its target read), the open neither
    /// follows one swapped in since nor waits on a FIFO's writer, and
    /// `fstat` on what was opened is the answer that counts. TerminalCore's
    /// own untracked count (`GitStatusModel.textLineCount`) opens a file the
    /// same way and goes by the same `fstat`; it counts a symlink as the one
    /// line Git counts for it, without reading through it, where this
    /// refuses one.
    static func countLines(atPath path: String, budget: inout Int) -> CompareCountsValue? {
        var named = stat()
        guard lstat(path, &named) == 0, (named.st_mode & S_IFMT) == S_IFREG else { return nil }
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino,
              Int(opened.st_size) <= untrackedFileLimit, Int(opened.st_size) <= budget
        else {
            close(descriptor)
            return nil
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        defer { close(descriptor) }
        // One byte past the limit, so a file that grew since the size check
        // is caught rather than counted short.
        let data: Data
        do {
            // Nil at the end of the file, which for an empty one is at once.
            data = try handle.read(upToCount: untrackedFileLimit + 1) ?? Data()
        } catch {
            return nil
        }
        guard data.count <= untrackedFileLimit else { return nil }
        budget -= data.count
        if data.isEmpty { return .lines(CompareLineCounts(added: 0, removed: 0)) }
        // Git's own test: a NUL in the first 8,000 bytes makes it binary.
        if data.prefix(8000).contains(0) { return .binary }
        var lines = data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
        if data.last != 0x0A { lines += 1 }
        return .lines(CompareLineCounts(added: lines, removed: 0))
    }
}
