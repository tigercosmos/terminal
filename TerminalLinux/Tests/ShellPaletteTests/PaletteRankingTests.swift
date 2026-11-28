//
//  PaletteRankingTests.swift
//  TerminalLinux
//

import Foundation
import Testing

@testable import ShellPalette

/// The ranking, against cases taken from what the macOS palette decides:
/// ties keep table order, sections are ranked apart and concatenated,
/// basename matches beat path matches, file ties sort as a file manager
/// would, and files stop at fifty. No display needed.
struct PaletteRankingTests {
    private func titles(_ entries: [PaletteEntry]) -> [String] { entries.map(\.title) }

    private func rank(_ query: String, _ commands: [PaletteEntry]) -> [String] {
        titles(PaletteRanking.filter(query: query, commands: commands, files: [], sessions: [], makeFileEntry: nil))
    }

    // MARK: The scorer

    @Test func scoresAreNormalizedAndRequireEveryCharacterInOrder() {
        var buffer = FuzzyBuffer()
        let query = FuzzyQuery("clear")
        let exact = FuzzyScorer.score(FuzzyText("clear"), against: query, buffer: &buffer)
        #expect(exact == 1)
        let partial = try! #require(FuzzyScorer.score(FuzzyText("Clear Terminal"), against: query, buffer: &buffer))
        #expect(partial > 0 && partial <= 1)
        #expect(FuzzyScorer.score(FuzzyText("Close Left Ear"), against: query, buffer: &buffer) != nil)
        #expect(FuzzyScorer.score(FuzzyText("lcear"), against: query, buffer: &buffer) == nil)
        #expect(FuzzyScorer.score(FuzzyText("Clea"), against: query, buffer: &buffer) == nil)
    }

    @Test func matchingIgnoresCase() {
        #expect(rank("CLEAR", [entry("Clear Terminal")]) == ["Clear Terminal"])
        #expect(rank("cLeAr", [entry("Clear Terminal")]) == ["Clear Terminal"])
    }

    @Test func highlightFollowsTheBestAlignment() {
        // The run at the word boundary, not the scattered first letters.
        #expect(FuzzyScorer.highlight(FuzzyText("Close Clear"), against: FuzzyQuery("clear")) == [6..<11])
        #expect(FuzzyScorer.highlight(FuzzyText("Split Right"), against: FuzzyQuery("sr")) == [0..<1, 6..<7])
        #expect(FuzzyScorer.highlight(FuzzyText("abc"), against: FuzzyQuery("x")) == nil)
    }

    // MARK: Commands

    /// Equal scores keep the table's order: macOS sorts by score, then by
    /// position in the list.
    @Test func tiesKeepTableOrder() {
        let commands = ["Split Right", "Split Left", "Split Down", "Split Up"].map { entry($0) }
        #expect(rank("split", commands) == ["Split Right", "Split Left", "Split Down", "Split Up"])
    }

    @Test func boundaryAndConsecutiveMatchesRankFirst() {
        // `s` starting a word beats `s` inside "Resize".
        #expect(rank("sd", [entry("Resize Pane Down"), entry("Split Down")]) == ["Split Down", "Resize Pane Down"])
        // A consecutive run beats the same letters scattered.
        #expect(rank("clear", [entry("Close Left Ear"), entry("Clear Terminal")]) == ["Clear Terminal", "Close Left Ear"])
        // Word starts beat letters in the middle of words.
        #expect(rank("tp", [entry("Setup"), entry("Toggle Pane")]) == ["Toggle Pane", "Setup"])
        // A prefix of the title beats the same word later behind a weaker start.
        #expect(rank("new", [entry("Renew Lease"), entry("New Session")]) == ["New Session", "Renew Lease"])
    }

    @Test func nonMatchesAreLeftOut() {
        #expect(rank("xyz", [entry("New Session"), entry("Split Right")]).isEmpty)
        #expect(rank("splitx", [entry("Split Right")]).isEmpty)
    }

    /// Space-separated words must each match, in any order.
    @Test func eachWordOfTheQueryMustMatch() {
        #expect(rank("right split", [entry("Split Right"), entry("Split Left")]) == ["Split Right"])
        #expect(rank("split  ", [entry("Split Right")]) == ["Split Right"])
    }

    @Test func emptyQueryListsCommandsThenSessionsAndNoFiles() {
        let result = PaletteRanking.filter(
            query: "  ", commands: [entry("B"), entry("A")], files: [file("a.txt")],
            sessions: [entry("zsh", section: .session)], makeFileEntry: { file, _ in entry(file.name, section: .file) }
        )
        #expect(titles(result) == ["B", "A", "zsh"])
    }

    @Test func sectionsAreRankedApartInCommandFileSessionOrder() {
        let result = PaletteRanking.filter(
            query: "term",
            commands: [entry("Clear Terminal")],
            files: [file("docs/terminal.md")],
            sessions: [entry("terminal", section: .session)],
            makeFileEntry: { file, _ in entry(file.name, section: .file) }
        )
        #expect(result.map(\.section) == [.command, .file, .session])
    }

    /// A session is found by its project's name and its directory, which
    /// macOS folds into the searchable text.
    @Test func sessionsMatchTheirProjectAndDirectory() {
        let sessions = [
            entry("zsh", section: .session, searchText: "zsh myrepo ~/src/myrepo"),
            entry("vim", section: .session, searchText: "vim notes ~/notes"),
        ]
        let result = PaletteRanking.filter(query: "myrepo", commands: [], files: [], sessions: sessions, makeFileEntry: nil)
        #expect(titles(result) == ["zsh"])
    }

    // MARK: Files

    @Test func aBasenameMatchOutranksAPathOnlyMatch() {
        var buffer = FuzzyBuffer()
        let ranked = PaletteRanking.matchingFiles(
            [file("main/docs/readme.md"), file("src/main.swift")], FuzzyQuery("main"), buffer: &buffer
        )
        #expect(ranked.map(\.file.relativePath) == ["src/main.swift", "main/docs/readme.md"])
        #expect(ranked[0].score > 1 && ranked[1].score <= 1)
    }

    /// A query naming the directory still finds the file, through the whole
    /// relative path.
    @Test func aDirectoryQualifiedQueryMatchesThePath() {
        var buffer = FuzzyBuffer()
        let ranked = PaletteRanking.matchingFiles(
            [file("src/app/view.swift"), file("tests/view.swift")], FuzzyQuery("srcview"), buffer: &buffer
        )
        #expect(ranked.map(\.file.relativePath) == ["src/app/view.swift"])
    }

    /// Equal scores sort like a file manager — numbers by value — in the
    /// order the index gave the files.
    @Test func fileTiesSortByPathNumerically() throws {
        var buffer = FuzzyBuffer()
        let ranked = PaletteRanking.matchingFiles(
            try #require(ProjectFileIndex.ordered([file("file10.txt"), file("file2.txt"), file("file1.txt")])),
            FuzzyQuery("file"), buffer: &buffer
        )
        #expect(ranked.map(\.file.relativePath) == ["file1.txt", "file2.txt", "file10.txt"])
    }

    @Test func filesStopAtFiftyAndKeepTheBest() throws {
        var files = (0..<120).map { file("noise/n\($0)/a_b_c_\($0).dat") }
        files.insert(file("abc.txt"), at: 60)
        files = try #require(ProjectFileIndex.ordered(files))
        var buffer = FuzzyBuffer()
        let ranked = PaletteRanking.matchingFiles(files, FuzzyQuery("abc"), buffer: &buffer)
        #expect(ranked.count == PaletteRanking.maxFileResults)
        #expect(ranked.first?.file.relativePath == "abc.txt")
        // Sorted best first, and nothing dropped outranks anything kept.
        #expect(zip(ranked, ranked.dropFirst()).allSatisfy { !PaletteRanking.ranksBefore($1, $0) })
        let kept = Set(ranked.map(\.file.relativePath))
        let weakest = ranked.last!
        for candidate in files where !kept.contains(candidate.relativePath) {
            guard let score = PaletteRanking.fileScore(candidate, FuzzyQuery("abc"), buffer: &buffer) else { continue }
            #expect(!PaletteRanking.ranksBefore(.init(file: candidate, score: score), weakest))
        }

        let result = PaletteRanking.filter(
            query: "abc", commands: [], files: files, sessions: [],
            makeFileEntry: { file, _ in entry(file.relativePath, section: .file) }
        )
        #expect(result.count == 50)
    }

    @Test func filenameHighlightIsClippedToTheBasename() {
        #expect(PaletteRanking.filenameHighlight(file("src/main.swift"), FuzzyQuery("main")) == [0..<4])
        // The query matched "src" in the directory and "ma" in the name.
        #expect(PaletteRanking.filenameHighlight(file("src/main.swift"), FuzzyQuery("srcma")) == [0..<2])
        #expect(PaletteRanking.filenameHighlight(file("a/b.txt"), FuzzyQuery("zz")).isEmpty)
    }

    @Test func filePartsAreSplitAtTheLastSlash() {
        let nested = file("src/app/main.swift", root: "/r")
        #expect(nested.name == "main.swift")
        #expect(nested.parentPath == "src/app")
        #expect(nested.absolutePath == "/r/src/app/main.swift")
        #expect(file("README").parentPath == nil)
    }
}
