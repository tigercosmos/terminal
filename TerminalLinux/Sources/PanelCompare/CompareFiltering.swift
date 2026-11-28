//
//  CompareFiltering.swift
//  TerminalLinux
//
//  The Compare panel's filter as terminal/ComparePanelView.swift
//  (`visibleEntries`) and TerminalCore's `GitCompareModel.applySearch`
//  apply it at c8401e4, run under a time limit.
//

import Dispatch
import Foundation
import TerminalCore

// Every pattern the filter fields take is the user's own text, and so is
// every file it is matched against — but the file contents may be anyone's:
// an agent's output, a cloned repository. ICU backtracks, so a query such as
// `(a+)+$` against a line of `a`s, or a glob such as `*a*a*a*a*a*b` against a
// long path, runs for longer than the user will live. macOS runs the
// content search on a detached task and the globs on the main thread with
// no limit; a search that never ends there pins a thread of the cooperative
// pool for good, and each further keystroke pins another, until the app's
// background work stops.
//
// So here both run off the main thread, on the same expressions macOS
// compiles (`CompareFilterCompiler` — the meaning of every field is exactly
// macOS's), and every match is made with `.reportProgress`: ICU calls back
// periodically *during* a match, which is where a deadline and a
// cancellation are checked. A filter that runs out of time stops and says
// so; it never narrows the list on a partial answer.

/// Set from the main actor when the work it was given to is superseded,
/// read from the thread doing it.
nonisolated final class CompareCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// Why a bounded run ended without an answer.
nonisolated enum CompareFilterStop: Error, Equatable, Sendable {
    /// The time limit ran out: the pattern is too slow for these inputs.
    case timedOut
    /// Superseded — new input, a new comparison, the panel going away.
    case cancelled
}

/// A regular expression's first match, abandoned at a deadline.
nonisolated enum BoundedRegex {
    enum Outcome: Equatable {
        case match
        case noMatch
        case stopped(CompareFilterStop)
    }

    /// Whether `expression` matches anywhere in `text`, giving up once
    /// `deadline` passes or `cancellation` is set. ICU reports progress every
    /// few thousand steps of a single match attempt, catastrophic
    /// backtracking included, so the check runs even inside one hopeless
    /// match — the probe behind this ran `(a+)+$` on 41 characters and was
    /// stopped at its 0.3 s deadline after about 3,000 callbacks.
    static func firstMatch(
        _ expression: NSRegularExpression, in text: String, deadline: DispatchTime,
        cancellation: CompareCancellation?
    ) -> Outcome {
        var outcome = Outcome.noMatch
        let range = NSRange(text.startIndex..., in: text)
        expression.enumerateMatches(in: text, options: [.reportProgress], range: range) { match, _, stop in
            if match != nil {
                outcome = .match
                stop.pointee = true
            } else if cancellation?.isCancelled == true {
                outcome = .stopped(.cancelled)
                stop.pointee = true
            } else if DispatchTime.now() >= deadline {
                outcome = .stopped(.timedOut)
                stop.pointee = true
            }
        }
        return outcome
    }
}

/// The include and exclude fields, compiled as macOS's
/// `CompareFilterCompiler.GlobMatcher` compiles them — split at top-level
/// commas, trimmed, each pattern expanded and translated, a pattern that
/// does not compile skipped — but matched under a deadline. Built from the
/// same public steps rather than wrapping `GlobMatcher`, whose matching has
/// no way to be stopped.
nonisolated struct CompareGlobFilter: @unchecked Sendable {
    /// Nil when the field holds no usable pattern: no filter at all.
    private let include: [NSRegularExpression]?
    private let exclude: [NSRegularExpression]?

    /// On the main actor, where TerminalCore's compiler lives; the matching
    /// is what runs elsewhere.
    @MainActor init(include: String, exclude: String) {
        self.include = Self.compile(include)
        self.exclude = Self.compile(exclude)
    }

    /// Whether neither field narrows anything.
    var isEmpty: Bool { include == nil && exclude == nil }

    @MainActor static func compile(_ input: String) -> [NSRegularExpression]? {
        let patterns = CompareFilterCompiler.splitTopLevelCommas(input)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !patterns.isEmpty else { return nil }
        let compiled = patterns.compactMap { pattern -> NSRegularExpression? in
            try? NSRegularExpression(
                pattern: CompareFilterCompiler.regexSource(forGlob: CompareFilterCompiler.expand(pattern))
            )
        }
        return compiled.isEmpty ? nil : compiled
    }

    /// The paths both fields let through: matched by some include pattern
    /// (when there are any) and by no exclude pattern.
    func passing(
        _ paths: [String], deadline: DispatchTime, cancellation: CompareCancellation?
    ) -> Result<Set<String>, CompareFilterStop> {
        var passed: Set<String> = []
        for path in paths {
            if let stop = CompareFilterLimits.stop(deadline, cancellation) { return .failure(stop) }
            if let include {
                switch Self.anyMatches(include, path, deadline, cancellation) {
                case .failure(let stop): return .failure(stop)
                case .success(false): continue
                case .success(true): break
                }
            }
            if let exclude {
                switch Self.anyMatches(exclude, path, deadline, cancellation) {
                case .failure(let stop): return .failure(stop)
                case .success(true): continue
                case .success(false): break
                }
            }
            passed.insert(path)
        }
        return .success(passed)
    }

    private static func anyMatches(
        _ expressions: [NSRegularExpression], _ path: String, _ deadline: DispatchTime,
        _ cancellation: CompareCancellation?
    ) -> Result<Bool, CompareFilterStop> {
        for expression in expressions {
            switch BoundedRegex.firstMatch(expression, in: path, deadline: deadline, cancellation: cancellation) {
            case .match: return .success(true)
            case .noMatch: continue
            case .stopped(let stop): return .failure(stop)
            }
        }
        return .success(false)
    }
}

/// The content search: `GitCompareModel.pathsMatching` under a deadline.
nonisolated enum CompareContentSearch {
    /// The paths among `paths` whose name, or whose working-tree contents,
    /// `expression` matches. A path whose name matches counts even when its
    /// contents cannot be read — a deleted file has no contents left to
    /// search. Contents are read as the model reads them
    /// (`GitFileContent.worktreeFile`: at most 5 MiB, text only, over ssh for
    /// a remote repository), one file at a time.
    static func matching(
        _ expression: NSRegularExpression, paths: [String], in root: GitDirectory,
        deadline: DispatchTime, cancellation: CompareCancellation?
    ) -> Result<Set<String>, CompareFilterStop> {
        var matches: Set<String> = []
        for path in paths {
            // ICU reports progress only once a match has run a while, so a
            // short name never reaches the checks inside it; reading files
            // over ssh is slow without any matching at all.
            if let stop = CompareFilterLimits.stop(deadline, cancellation) { return .failure(stop) }
            switch BoundedRegex.firstMatch(expression, in: path, deadline: deadline, cancellation: cancellation) {
            case .match:
                matches.insert(path)
                continue
            case .stopped(let stop):
                return .failure(stop)
            case .noMatch:
                break
            }
            var failure: String?
            let contents = GitFileContent.worktreeFile(root: root, path: path, error: &failure)
            guard failure == nil, !contents.isEmpty else { continue }
            switch BoundedRegex.firstMatch(expression, in: contents, deadline: deadline, cancellation: cancellation) {
            case .match: matches.insert(path)
            case .noMatch: break
            case .stopped(let stop): return .failure(stop)
            }
        }
        return .success(matches)
    }
}

/// How long one filter run may take before it stops and says so, in
/// seconds. The globs see only paths, so a run that needs more than a second
/// is a pathological pattern, not a large tree: 5,000 paths through ten
/// patterns take milliseconds. The content search reads files, so it gets
/// longer — enough for thousands of ordinary files, not for a hopeless
/// expression.
nonisolated enum CompareFilterLimits {
    static let globSeconds: Double = 1
    static let searchSeconds: Double = 8

    static func deadline(after seconds: Double) -> DispatchTime {
        .now() + .milliseconds(Int(seconds * 1000))
    }

    /// Why a run should stop now, between two inputs; nil to go on.
    static func stop(_ deadline: DispatchTime, _ cancellation: CompareCancellation?) -> CompareFilterStop? {
        if cancellation?.isCancelled == true { return .cancelled }
        if DispatchTime.now() >= deadline { return .timedOut }
        return nil
    }
}
