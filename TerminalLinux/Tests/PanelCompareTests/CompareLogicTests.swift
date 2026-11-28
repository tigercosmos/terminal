//
//  CompareLogicTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
import Testing
import TerminalCore

@testable import PanelCompare

/// What the panel decides without drawing: the picker's choices, the
/// typed-revision checks, the line counts, and the bounded filters. No
/// display needed.
@Suite struct CompareLogicTests {
    /// Three commits by two authors, newest first, as `git log` lists
    /// them and the panel reads them.
    private func recentCommits() throws -> [CompareCommit] {
        let repo = try TestRepo("commits")
        try repo.write("a.txt", "1\n")
        try repo.commitAll("Fix the parser")
        try repo.write("a.txt", "2\n")
        try repo.commitAll("Add main menu")
        try repo.write("a.txt", "3\n")
        try repo.git("add", "-A")
        try repo.git("-c", "user.name=Grace", "commit", "-q", "-m", "Tidy")
        let commits = CompareRecentCommits.load(in: GitDirectory(repo.path))
        #expect(commits.map(\.subject) == ["Tidy", "Add main menu", "Fix the parser"])
        #expect(commits.map(\.author) == ["Grace", "Compare Tests", "Compare Tests"])
        #expect(commits.first?.hash == (try repo.head()))
        #expect(commits.first?.shortHash == String((try repo.head()).prefix(7)))
        return commits
    }

    @Test func recentCommitsAreReadAndOddRecordsDropped() throws {
        _ = try recentCommits()
        let hash = String(repeating: "a", count: 40)
        let good = "\u{1e}\(hash)\u{1f}aaaaaaa\u{1f}Subject\u{1f}Ada\u{1f}1700000000"
        let extraField = "\n\u{1e}\(hash)\u{1f}aaaaaaa\u{1f}Sub\u{1f}ject\u{1f}Ada\u{1f}1700000000"
        let notAHash = "\n\u{1e}--output\u{1f}x\u{1f}Subject\u{1f}Ada\u{1f}1700000000"
        let parsed = CompareRecentCommits.parse(good + extraField + notAHash)
        #expect(parsed.map(\.subject) == ["Subject"])
        // Not a repository: nothing, not an error.
        #expect(CompareRecentCommits.load(in: GitDirectory(try Sandbox.directory("not-a-repo"))).isEmpty)
    }

    // MARK: The picker

    @Test func choicesListBranchesThenCommitsThenTheTypedRevision() throws {
        let commits = try recentCommits()
        let (tidy, menu, parser) = (commits[0], commits[1], commits[2])
        let all = CompareChoices.choices(
            query: "", localBranches: ["feature", "main"], remoteBranches: ["origin/main"], recentCommits: commits
        )
        #expect(all == [.branch("feature"), .branch("main"), .branch("origin/main"), .commit(tidy), .commit(menu), .commit(parser)])

        // Case-insensitive over branch names and commit subjects; what was
        // typed comes last, since no branch is called exactly that.
        let main = CompareChoices.choices(
            query: " MAIN ", localBranches: ["feature", "main"], remoteBranches: ["origin/main"], recentCommits: commits
        )
        #expect(main == [.branch("main"), .branch("origin/main"), .commit(menu), .revision("MAIN")])

        // An exact branch name adds no typed row: choosing the branch is the
        // same thing.
        let exact = CompareChoices.choices(query: "main", localBranches: ["main"], remoteBranches: [], recentCommits: [])
        #expect(exact == [.branch("main")])

        // Commits by short hash and by author too.
        let byHash = CompareChoices.choices(query: parser.shortHash, localBranches: [], remoteBranches: [], recentCommits: commits)
        #expect(byHash.first == .commit(parser))
        #expect(byHash.last == .revision(parser.shortHash))
        let byAuthor = CompareChoices.choices(query: "grace", localBranches: [], remoteBranches: [], recentCommits: commits)
        #expect(byAuthor == [.commit(tidy), .revision("grace")])

        // Branches marked current by name, commits by the resolved commit.
        #expect(CompareChoices.isCurrent(.branch("main"), target: nil) == false)
        #expect(CompareChoices.isCurrent(.revision("main"), target: nil) == false)
    }

    @Test func choosingKeepsBranchesTrackingAndPinsTheRest() throws {
        let pinned = try recentCommits()[0]
        let branches = (local: ["main"], remote: ["origin/dev"])
        func request(_ choice: CompareTargetChoice) -> CompareTargetRequest {
            CompareChoices.request(for: choice, localBranches: branches.local, remoteBranches: branches.remote)
        }
        #expect(request(.branch("main")) == CompareTargetRequest(revision: "main", kind: .branch))
        #expect(request(.commit(pinned)) == CompareTargetRequest(revision: pinned.hash, kind: .revision))
        // Typing a branch's name tracks the branch, as on macOS.
        #expect(request(.revision("origin/dev")) == CompareTargetRequest(revision: "origin/dev", kind: .branch))
        #expect(request(.revision("HEAD~2")) == CompareTargetRequest(revision: "HEAD~2", kind: .revision))
    }

    @Test func typedRevisionsThatCouldBeOptionsOrEscapesAreRefused() {
        for text in ["-x", "--output=/tmp/owned", "  --exec=sh", "\t-p", "\n-v"] {
            #expect(CompareChoices.problem(withTypedRevision: text) == .leadingDash, "\(text.debugDescription)")
        }
        for text in ["HEAD\n--output=x", "main\u{1b}[31m", "v1\u{7f}", "a\u{85}b", "x\ty"] {
            #expect(CompareChoices.problem(withTypedRevision: text) == .controlCharacter, "\(text.debugDescription)")
        }
        for text in ["HEAD~2", "v1.0", "origin/main", ":/fix", "@{-1}", "a-b", "$(touch pwned)"] {
            #expect(CompareChoices.problem(withTypedRevision: text) == nil, "\(text.debugDescription)")
        }
    }

    @Test func onlyRepeatedNamesShowTheirDirectory() {
        let names = CompareChoices.ambiguousNames(["App.swift", "App.swift", "README.md"])
        #expect(names == ["App.swift"])
    }

    // MARK: Line counts

    @Test func numstatParsesRenamesBinariesAndAwkwardNames() {
        let output = "3\t1\tSources/App.swift\0" + "0\t0\t\0Sources/Old.swift\0Sources/New.swift\0"
            + "-\t-\timage.png\0" + "2\t0\ta\ttab\nnewline.txt\0"
        let counts = CompareLineCountLoader.parseNumstat(output)
        #expect(counts["Sources/App.swift"] == .lines(CompareLineCounts(added: 3, removed: 1)))
        #expect(counts["Sources/New.swift"] == .lines(CompareLineCounts(added: 0, removed: 0)))
        #expect(counts["Sources/Old.swift"] == nil)
        #expect(counts["image.png"] == .binary)
        #expect(counts["a\ttab\nnewline.txt"] == .lines(CompareLineCounts(added: 2, removed: 0)))
        #expect(CompareLineCountLoader.parseNumstat("").isEmpty)
        // Truncated output yields what is whole, never a crash.
        #expect(CompareLineCountLoader.parseNumstat("1\t2\t\0only-old").isEmpty)
    }

    @Test func untrackedFilesAreCountedWithinBounds() throws {
        let directory = try Sandbox.directory("counts")
        func write(_ name: String, _ data: Data) -> String {
            let path = directory + "/" + name
            _ = FileManager.default.createFile(atPath: path, contents: data)
            return path
        }
        var budget = 1 << 30
        #expect(CompareLineCountLoader.countLines(atPath: write("two", Data("a\nb\n".utf8)), budget: &budget)
            == .lines(CompareLineCounts(added: 2, removed: 0)))
        #expect(CompareLineCountLoader.countLines(atPath: write("open", Data("a\nb".utf8)), budget: &budget)
            == .lines(CompareLineCounts(added: 2, removed: 0)))
        #expect(CompareLineCountLoader.countLines(atPath: write("empty", Data()), budget: &budget)
            == .lines(CompareLineCounts(added: 0, removed: 0)))
        #expect(CompareLineCountLoader.countLines(atPath: write("nul", Data([0x61, 0x00, 0x0A])), budget: &budget) == .binary)
        let large = write("large", Data(count: CompareLineCountLoader.untrackedFileLimit + 1))
        #expect(CompareLineCountLoader.countLines(atPath: large, budget: &budget) == nil)
        #expect(CompareLineCountLoader.countLines(atPath: directory, budget: &budget) == nil)
        #expect(CompareLineCountLoader.countLines(atPath: directory + "/missing", budget: &budget) == nil)
        var spent = 2
        #expect(CompareLineCountLoader.countLines(atPath: directory + "/two", budget: &spent) == nil)
    }

    /// Only a regular file is read. An untracked symlink to a key file had
    /// its target read and counted, and a FIFO blocked the loader on its
    /// writer; both are now refused by what they are, not by their names.
    @Test func untrackedLinksAndSpecialFilesAreNotRead() throws {
        let directory = try Sandbox.directory("special")
        let secret = directory + "/secret"
        _ = FileManager.default.createFile(atPath: secret, contents: Data("one\ntwo\n".utf8))
        try FileManager.default.createSymbolicLink(atPath: directory + "/link", withDestinationPath: secret)
        #expect(mkfifo(directory + "/fifo", 0o600) == 0)
        var budget = 1 << 30
        #expect(CompareLineCountLoader.countLines(atPath: directory + "/link", budget: &budget) == nil)
        let start = Date()
        #expect(CompareLineCountLoader.countLines(atPath: directory + "/fifo", budget: &budget) == nil)
        #expect(Date().timeIntervalSince(start) < 1)
        #expect(budget == 1 << 30)
        #expect(CompareLineCountLoader.countLines(atPath: secret, budget: &budget) == .lines(CompareLineCounts(added: 2, removed: 0)))
    }

    /// A path that is not UTF-8 costs only its own count, never the others'.
    @Test func anUndecodablePathCostsOnlyItsOwnCount() {
        // One typed record per line: Swift 6.2 cannot type-check a chain of
        // `Data` and array literals in reasonable time.
        let records: [[UInt8]] = [
            Array("1\t2\tgood.txt\u{0}".utf8),
            Array("3\t4\tbad".utf8) + [0xFF, 0],
            Array("5\t6\t\u{0}old".utf8) + [0xFE, 0] + Array("new.txt\u{0}".utf8),
            Array("7\t8\t\u{0}from.txt\u{0}to".utf8) + [0xFE, 0],
            Array("9\t9\tlast.txt\u{0}".utf8),
        ]
        let output = Data(records.joined())
        let counts = CompareLineCountLoader.parseNumstat(output)
        #expect(counts == [
            "good.txt": .lines(CompareLineCounts(added: 1, removed: 2)),
            "new.txt": .lines(CompareLineCounts(added: 5, removed: 6)),
            "last.txt": .lines(CompareLineCounts(added: 9, removed: 9)),
        ])
    }

    @Test func countsComeFromTheSameComparisonAsTheList() throws {
        let repo = try TestRepo.withChanges()
        let base = try repo.git("rev-parse", "main").trimmingCharacters(in: .whitespacesAndNewlines)
        let counts = CompareLineCountLoader.load(
            against: base, untracked: ["notes.txt"], in: GitDirectory(repo.path), cancellation: nil
        )
        #expect(counts["Sources/App.swift"] == .lines(CompareLineCounts(added: 2, removed: 1)))
        #expect(counts["Sources/Added.swift"] == .lines(CompareLineCounts(added: 2, removed: 0)))
        #expect(counts["docs/remove.txt"] == .lines(CompareLineCounts(added: 0, removed: 1)))
        #expect(counts["Sources/New.swift"] == .lines(CompareLineCounts(added: 0, removed: 0)))
        #expect(counts["notes.txt"] == .lines(CompareLineCounts(added: 2, removed: 0)))
    }

    // MARK: Bounded matching

    @Test func aHopelessExpressionStopsAtItsDeadline() throws {
        let expression = try NSRegularExpression(pattern: "(a+)+$")
        let text = String(repeating: "a", count: 40) + "b"
        let started = Date()
        let outcome = BoundedRegex.firstMatch(expression, in: text, deadline: .now() + .milliseconds(200), cancellation: nil)
        #expect(outcome == .stopped(.timedOut))
        #expect(Date().timeIntervalSince(started) < 3)

        let cancelled = CompareCancellation()
        cancelled.cancel()
        #expect(BoundedRegex.firstMatch(expression, in: text, deadline: .now() + .seconds(60), cancellation: cancelled)
            == .stopped(.cancelled))

        // And an ordinary one answers.
        let word = try NSRegularExpression(pattern: "needle")
        #expect(BoundedRegex.firstMatch(word, in: "a needle here", deadline: .now() + .seconds(5), cancellation: nil) == .match)
        #expect(BoundedRegex.firstMatch(word, in: "nothing", deadline: .now() + .seconds(5), cancellation: nil) == .noMatch)
    }

    /// The globs mean exactly what macOS's `GlobMatcher` makes of them.
    @Test func globsMatchAsMacOSInterpretsThem() {
        let paths = [
            "README.md", "Sources/App.swift", "Sources/App/View.swift", "Tests/AppTests.swift",
            "node_modules/pkg/index.js", "web/src/index.tsx", "web/src/util.ts", "terminal/Foo.swift", "a,b.txt",
        ]
        let patterns = [
            "*.swift", "Sources/", "**/*Test*", "node_modules", "*.{ts,tsx}", "README.md", "terminal/, *.md",
            "Sources/*.swift", "a\\,b.txt", "[", "  ", "", "**", "?EADME.md",
        ]
        for pattern in patterns {
            let ours = CompareGlobFilter(include: pattern, exclude: "")
            let reference = CompareFilterCompiler.GlobMatcher(pattern)
            #expect(ours.isEmpty == (reference == nil), "\(pattern)")
            guard let reference else { continue }
            let passing = ours.passing(paths, deadline: .now() + .seconds(5), cancellation: nil)
            #expect(passing == .success(Set(paths.filter { reference.matches($0) })), "\(pattern)")
        }
        // Exclude drops what it matches; both fields at once intersect.
        let both = CompareGlobFilter(include: "*.swift", exclude: "Tests/")
        #expect(both.passing(paths, deadline: .now() + .seconds(5), cancellation: nil)
            == .success(["Sources/App.swift", "Sources/App/View.swift", "terminal/Foo.swift"]))
    }

    /// The limits hold between inputs too, where no match is running to
    /// report progress: many short paths, or slow reads.
    @Test func runsStopBetweenInputs() throws {
        let paths = (0..<1_000).map { "dir/file-\($0).txt" }
        let glob = CompareGlobFilter(include: "*.txt", exclude: "")
        #expect(glob.passing(paths, deadline: .now(), cancellation: nil) == .failure(.timedOut))
        let cancelled = CompareCancellation()
        cancelled.cancel()
        #expect(glob.passing(paths, deadline: .now() + .seconds(60), cancellation: cancelled) == .failure(.cancelled))
        let expression = try NSRegularExpression(pattern: "x")
        let root = GitDirectory(try Sandbox.directory("between"))
        #expect(CompareContentSearch.matching(expression, paths: paths, in: root, deadline: .now(), cancellation: nil)
            == .failure(.timedOut))
        #expect(CompareContentSearch.matching(expression, paths: paths, in: root, deadline: .now() + .seconds(60), cancellation: cancelled)
            == .failure(.cancelled))
    }

    @Test func aHopelessGlobStopsAtItsDeadline() {
        let glob = CompareGlobFilter(include: String(repeating: "*a", count: 24) + "*b", exclude: "")
        let path = String(repeating: "a", count: 300)
        let started = Date()
        #expect(glob.passing([path], deadline: .now() + .milliseconds(300), cancellation: nil) == .failure(.timedOut))
        #expect(Date().timeIntervalSince(started) < 3)
    }

    @Test func theContentSearchMatchesNamesAndContentsAndStopsWhenHopeless() throws {
        let repo = try TestRepo.withChanges()
        let root = GitDirectory(repo.path)
        let paths = ["Sources/App.swift", "Sources/Added.swift", "docs/remove.txt", "notes.txt"]
        func search(_ configure: (inout CompareFilter) -> Void) throws -> Result<Set<String>, CompareFilterStop> {
            var filter = CompareFilter()
            configure(&filter)
            guard case .matcher(let expression) = CompareFilterCompiler.search(filter) else {
                throw TestFailure("did not compile")
            }
            return CompareContentSearch.matching(expression, paths: paths, in: root, deadline: .now() + .seconds(10), cancellation: nil)
        }
        // Case-insensitive by default; case-sensitive on request.
        #expect(try search { $0.query = "needle" } == .success(["Sources/App.swift", "Sources/Added.swift"]))
        #expect(try search { $0.query = "Needle"; $0.matchCase = true } == .success(["Sources/App.swift"]))
        // Whole word: `needle` stands alone in one file and inside nothing
        // else; `need` is a word in neither.
        #expect(try search { $0.query = "need"; $0.wholeWord = true } == .success([]))
        // A literal is literal; a regex is a regex.
        #expect(try search { $0.query = "answer = 4." } == .success([]))
        #expect(try search { $0.query = "answer = 4."; $0.useRegex = true } == .success(["Sources/App.swift"]))
        // A deleted file has no contents, but its name still matches.
        #expect(try search { $0.query = "remove" } == .success(["docs/remove.txt"]))

        try repo.write("notes.txt", String(repeating: "a", count: 64) + "b\n")
        let started = Date()
        guard case .matcher(let hopeless) = CompareFilterCompiler.search({
            var filter = CompareFilter()
            filter.query = "(a+)+$"
            filter.useRegex = true
            return filter
        }()) else { throw TestFailure("did not compile") }
        let result = CompareContentSearch.matching(
            hopeless, paths: ["notes.txt"], in: root, deadline: .now() + .milliseconds(300), cancellation: nil
        )
        #expect(result == .failure(.timedOut))
        #expect(Date().timeIntervalSince(started) < 3)
    }

    /// The note under a remote repository's header names the host, which
    /// the user's ssh command line or a config alias spelled — shown raw,
    /// where the Git panel's note showed it cleaned.
    @Test func theRemoteNoteShowsTheHostAsItReallyReads() {
        #expect(ComparePanel.readOnlyNote(host: "build\u{202E}box\nother")
            == CompareText.readOnly(host: "build\u{FFFD}box\u{240A}other"))
        #expect(ComparePanel.readOnlyNote(host: "build.example") == CompareText.readOnly(host: "build.example"))
    }

    /// A picked commit's subject and author are a person's writing: the
    /// picker shows their emoji whole — a variation selector, a skin tone's
    /// joiner — and still shows an override. Its hash and a branch's name
    /// are names, every invisible character shown.
    @MainActor @Test func thePickerShowsASubjectsEmojiWhole() {
        let commit = CompareCommit(
            hash: "0123456789abcdef", shortHash: "0123456",
            subject: "Ship \u{2714}\u{FE0F} \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} \u{202E}gol",
            author: "Ana \u{1F9D1}\u{1F3FD}\u{200D}\u{1F4BB}", relativeDate: "now"
        )
        let item = CompareChoiceItem(choice: .commit(commit), isCurrent: false)
        #expect(item.title == "Ship \u{2714}\u{FE0F} \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} \u{FFFD}gol")
        #expect(item.detail == "0123456 · Ana \u{1F9D1}\u{1F3FD}\u{200D}\u{1F4BB} · now")
        let branch = CompareChoiceItem(choice: .branch("re\u{200D}lease\u{FE0F}"), isCurrent: false)
        #expect(branch.title == "re\u{FFFD}lease\u{FFFD}")
    }
}
