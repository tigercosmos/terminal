//
//  CompareChoices.swift
//  TerminalLinux
//
//  Ported from terminal/ComparePanelView.swift (`TargetChoice`,
//  `pickerChoices`, `isCurrentTarget`, `choose`, `ambiguousNames`,
//  `statusName`) at c8401e4.
//

import Foundation
import TerminalCore

// The parts of the Compare panel that decide rather than draw: what the
// target picker offers and in which order, what choosing one means, and how
// a row is named. No GTK here, so the tests read it without a display.

/// One recent commit the picker offers: what its row shows, and the hash
/// that choosing it pins the comparison to.
nonisolated struct CompareCommit: Equatable, Sendable {
    var hash: String
    var shortHash: String
    var subject: String
    var author: String
    /// "2 days ago", as the Git panel words it.
    var relativeDate: String

    init(hash: String, shortHash: String, subject: String, author: String, relativeDate: String) {
        self.hash = hash
        self.shortHash = shortHash
        self.subject = subject
        self.author = author
        self.relativeDate = relativeDate
    }

    init(_ commit: GitStatusModel.RecentCommit) {
        self.init(
            hash: commit.hash, shortHash: commit.shortHash, subject: commit.subject, author: commit.author,
            relativeDate: commit.relativeDate
        )
    }
}

/// The picker's recent commits.
///
/// `GitCompareModel.recentCommits` is meant to supply them, but at c8401e4
/// the model asks `git log` for five fields per commit and parses the answer
/// with `GitStatusModel.parseRecentCommits`, which wants seven (it also
/// reads the parents and the decorations), so every record is dropped and
/// the list is always empty — on macOS too. Until that is fixed in
/// TerminalCore the panel reads the same 20 commits itself, with the same
/// `git log`, and uses the model's list whenever it has one.
nonisolated enum CompareRecentCommits {
    /// macOS's `git log -n 20`.
    static let limit = 20

    static func load(in root: GitDirectory) -> [CompareCommit] {
        let log = GitCommand.runData(
            ["log", "-n", "\(limit)", "--pretty=format:%x1e%H%x1f%h%x1f%s%x1f%an%x1f%ct"], in: root, timeout: 15
        )
        guard log.status == 0 else { return [] }
        return parse(log.stdout)
    }

    /// Each commit decoded on its own: a subject or an author that is not
    /// UTF-8 drops its commit from the picker rather than every commit.
    static func parse(_ output: Data) -> [CompareCommit] {
        GitCommand.records(output, separatedBy: 0x1E).compactMap(\.exact).flatMap { parse("\u{1e}" + $0) }
    }

    /// One record per commit, each led by a record separator and split into
    /// five unit-separated fields. A subject that itself holds one of the
    /// separators makes its record the wrong shape, and that record is
    /// dropped rather than misread.
    static func parse(_ output: String) -> [CompareCommit] {
        output.split(separator: "\u{1e}").compactMap { record in
            let fields = record.trimmingCharacters(in: .newlines)
                .split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 5, let seconds = TimeInterval(fields[4]),
                  fields[0].count >= 40, fields[0].allSatisfy(\.isHexDigit)
            else { return nil }
            let date = Date(timeIntervalSince1970: seconds)
            return CompareCommit(
                hash: fields[0], shortHash: fields[1], subject: fields[2], author: fields[3],
                relativeDate: date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
            )
        }
    }
}

/// One thing the working tree can be compared against.
nonisolated enum CompareTargetChoice: Equatable, Identifiable, Sendable {
    case branch(String)
    case commit(CompareCommit)
    /// Whatever was typed, when it matches nothing in the lists — a tag, a
    /// SHA, `HEAD~2`. Resolved when chosen, and reported if it does not.
    case revision(String)

    var id: String {
        switch self {
        case .branch(let name): "b:" + name
        case .commit(let commit): "c:" + commit.hash
        case .revision(let text): "r:" + text
        }
    }
}

/// What `GitCompareModel.setTarget` is called with for a choice.
nonisolated struct CompareTargetRequest: Equatable, Sendable {
    var revision: String
    var kind: GitCompareModel.Target.Kind
}

nonisolated enum CompareChoices {
    /// Branches first — a branch is the usual answer and tracks its tip —
    /// then commits, then whatever was typed if it matched neither. Typing
    /// filters branches and commits together: a branch by its name; a
    /// commit by its subject, short hash or author; all case-insensitively.
    static func choices(
        query rawQuery: String, localBranches: [String], remoteBranches: [String],
        recentCommits: [CompareCommit]
    ) -> [CompareTargetChoice] {
        let query = rawQuery.trimmingCharacters(in: .whitespaces)
        let branches = (localBranches + remoteBranches).filter {
            query.isEmpty || $0.localizedCaseInsensitiveContains(query)
        }
        let commits = recentCommits.filter {
            query.isEmpty
                || $0.subject.localizedCaseInsensitiveContains(query)
                || $0.shortHash.localizedCaseInsensitiveContains(query)
                || $0.author.localizedCaseInsensitiveContains(query)
        }
        var choices = branches.map(CompareTargetChoice.branch) + commits.map(CompareTargetChoice.commit)
        if !query.isEmpty, !branches.contains(query) {
            choices.append(.revision(query))
        }
        return choices
    }

    /// Whether `choice` is what the comparison reads now: a branch by name,
    /// a commit by the commit the target resolved to. A typed revision is
    /// never marked, as on macOS.
    static func isCurrent(_ choice: CompareTargetChoice, target: GitCompareModel.Target?) -> Bool {
        switch choice {
        case .branch(let name): target?.name == name
        case .commit(let commit): target?.oid == commit.hash
        case .revision: false
        }
    }

    /// A branch keeps tip-tracking semantics however it was picked, so
    /// typing `main` behaves the same as choosing it from the list;
    /// everything else is pinned to the commit it resolves to.
    static func request(
        for choice: CompareTargetChoice, localBranches: [String], remoteBranches: [String]
    ) -> CompareTargetRequest {
        switch choice {
        case .branch(let name):
            return CompareTargetRequest(revision: name, kind: .branch)
        case .commit(let commit):
            return CompareTargetRequest(revision: commit.hash, kind: .revision)
        case .revision(let text):
            let isBranch = localBranches.contains(text) || remoteBranches.contains(text)
            return CompareTargetRequest(revision: text, kind: isBranch ? .branch : .revision)
        }
    }

    /// Why a typed revision is refused before it reaches Git, or nil when it
    /// may go on to `GitCompareModel.setTarget` — which trims it, refuses a
    /// leading `-` itself, and passes it to Git only as one argument after
    /// `--end-of-options`.
    ///
    /// Refused here as well: control characters. Git would only fail to
    /// resolve them, but the failure message quotes the text, and a pasted
    /// escape sequence or a line break has no business in a banner. A
    /// leading `-` is checked here too, so the refusal never depends on what
    /// the model does with the text.
    enum RevisionProblem: Equatable, Sendable {
        case leadingDash
        case controlCharacter
    }

    static func problem(withTypedRevision text: String) -> RevisionProblem? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("-") { return .leadingDash }
        if trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }) {
            return .controlCharacter
        }
        return nil
    }

    /// File names that appear on more than one row, and so need their
    /// directory shown to be told apart. Nearly every row of a comparison
    /// shares one directory, so macOS prints it only where it tells two
    /// files apart.
    static func ambiguousNames(_ fileNames: [String]) -> Set<String> {
        var seen: Set<String> = []
        var repeated: Set<String> = []
        for name in fileNames where !seen.insert(name).inserted {
            repeated.insert(name)
        }
        return repeated
    }
}
