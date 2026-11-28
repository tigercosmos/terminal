//
//  HistoryTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing

@testable import WorkspaceModel

/// The scrollback store and what goes into it.
struct HistoryTests {
    @Test func theStoreRoundTripsPrivately() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let store = TerminalHistoryStore(paths: temporary.paths)
        #expect(store.load().isEmpty, "no file is no history")

        let histories = ["A": "\u{1b}[31mred\r\nline\u{1b}[0m", "B": "日本語 ✓"]
        try store.save(histories)
        #expect(store.load() == histories)
        #expect(try permissions(of: store.fileURL) == 0o600)
        #expect(try permissions(of: temporary.paths.stateDirectory) == 0o700)
        // The macOS format: one JSON object of key to text.
        let decoded = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: store.fileURL))
        #expect(decoded == histories)

        // Each save replaces the whole set, pruning what is gone.
        try store.save(["B": "kept"])
        #expect(store.load() == ["B": "kept"])

        // Nothing to keep removes the file.
        try store.save([:])
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
        try store.save([:])
    }

    /// Nothing to keep removes the file with `unlink`, which refuses a
    /// directory: one found where the history goes stays, with what is in it.
    @Test func aDirectoryWhereTheHistoryGoesIsNeverRemoved() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let store = TerminalHistoryStore(paths: temporary.paths)
        try FileManager.default.createDirectory(at: store.fileURL, withIntermediateDirectories: true)
        let inside = store.fileURL.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: inside)

        #expect(throws: (any Error).self) { try store.save([:]) }
        #expect(FileManager.default.contents(atPath: inside.path) == Data("keep".utf8))
    }

    @Test func anUnreadableStoreIsEmpty() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let store = TerminalHistoryStore(paths: temporary.paths)
        try AppPaths.createDirectory(at: temporary.paths.stateDirectory)
        try Data("{".utf8).write(to: store.fileURL)
        #expect(store.load().isEmpty)
    }

    @Test func capturesAreBoundedToTheLastRows() throws {
        let capture = (1...600).map { "line \($0)" }.joined(separator: "\r\n") + "\r\n\r\n"
        let history = try #require(TerminalHistorySerializer.normalized(capture))
        let lines = history.components(separatedBy: "\r\n")
        #expect(TerminalHistorySerializer.persistedLineLimit == 500)
        #expect(lines.count == 500)
        #expect(lines.first == "line 101")
        #expect(lines.last == "line 600")
        #expect(TerminalHistorySerializer.normalized("   \r\n\u{1b}[0m\r\n") == nil)
    }

    /// A capture of a restored terminal holds the divider written at the
    /// last restore; saving it again would stack one more per relaunch, in
    /// whatever language it was written.
    @Test func oldDividersAreDropped() throws {
        let capture = [
            "before",
            TerminalHistorySerializer.restoredBanner(),
            TerminalHistorySerializer.restoredBanner(label: "セッション内容を復元しました"),
            TerminalHistorySerializer.restoredBanner(label: "Sitzung wiederhergestellt"),
            "after",
        ].joined(separator: "\r\n")
        let history = try #require(TerminalHistorySerializer.normalized(capture, bannerLabel: "Sitzung wiederhergestellt"))
        #expect(history == "before\r\nafter")
    }

    @Test func theReplayEndsWithTheDividerOnItsOwnLine() {
        let banner = TerminalHistorySerializer.restoredBanner()
        #expect(TerminalHistoryText.visibleText(in: banner) == "──── Session Contents Restored ────")
        #expect(TerminalHistorySerializer.replayContents(history: "a") == "a\r\n" + banner + "\r\n")
        #expect(TerminalHistorySerializer.replayContents(history: "a\n") == "a\n" + banner + "\r\n")
    }

    // MARK: - Inert replay

    /// Pieces of what a hostile or damaged history file can hold: every
    /// kind of string sequence with each terminator and none, queries whose
    /// answer would be typed into the new shell, C1 forms, mode changes,
    /// sequences cut short, and the text and SGR that must survive.
    static let fragments = [
        "\u{1b}]52;c;Q0xJUC1TRUNSRVQ=\u{07}", "\u{1b}]52;c;?\u{1b}\\", "\u{1b}]0;title\u{9c}",
        "\u{1b}]8;;https://example.com\u{07}link\u{1b}]8;;\u{07}", "\u{9d}52;c;QUJD\u{07}",
        "\u{1b}P+q544e\u{1b}\\", "\u{90}1$r\u{9c}", "\u{1b}_apc\u{1b}\\", "\u{1b}^pm\u{07}", "\u{1b}Xsos\u{07}",
        "\u{1b}[6n", "\u{1b}[c", "\u{1b}[>0c", "\u{1b}[2J", "\u{1b}[?1049h", "\u{1b}[?2004h", "\u{1b}[5;5H",
        "\u{9b}6n", "\u{9b}31m", "\u{1b}c", "\u{1b}7", "\u{1b}(B", "\u{1b}#8", "\u{1b}", "\u{1b}[", "\u{1b}]",
        "\u{1b}[31", "\u{1b}[31;", "\u{1b}]52;c;", "\u{1b}[" + String(repeating: "1;", count: 100) + "m",
        "\u{07}", "\u{00}", "\u{7f}", "\u{85}", "\u{0e}", "\u{18}", "\u{1a}",
        "\u{1b}[38;2;1;2;3m", "\u{1b}[1;31m", "\u{1b}[m", "\u{1b}[4:3m", "\u{1b}[0m",
        "\r\n", "\n", "\r", "\t", "$ ls", "日本語 ✓",
    ]

    /// Holds when the only escape sequences left are complete SGR ones and
    /// the only control characters newline, carriage return and tab —
    /// checked independently of the sanitizer's own parsing.
    static func isInert(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        let parameters = Set("0123456789;:".unicodeScalars)
        var index = 0
        while index < scalars.count {
            let value = scalars[index].value
            if value == 0x1b {
                guard index + 1 < scalars.count, scalars[index + 1] == "[" else { return false }
                var cursor = index + 2
                while cursor < scalars.count, parameters.contains(scalars[cursor]) { cursor += 1 }
                guard cursor < scalars.count, scalars[cursor] == "m" else { return false }
                index = cursor + 1
                continue
            }
            if (value < 0x20 && ![0x09, 0x0a, 0x0d].contains(value)) || (0x7f...0x9f).contains(value) {
                return false
            }
            index += 1
        }
        return true
    }

    @Test func restoredHistoryIsInertWhateverTheFileHolds() {
        var generator = SplitMix64(seed: 0x5eed)
        var inputs = Self.fragments + Self.fragments.map { "before " + $0 + " after\r\n" }
        for _ in 0..<400 {
            let count = Int(generator.next() % 12) + 1
            inputs.append((0..<count).map { _ in
                Self.fragments[Int(generator.next() % UInt64(Self.fragments.count))]
            }.joined())
        }
        // Every cut of a run of sequences: a file whose entry was truncated
        // in the middle of any of them, at either end.
        let run = Self.fragments.joined()
        let scalars = Array(run.unicodeScalars)
        for cut in 0...scalars.count {
            inputs.append(String(String.UnicodeScalarView(scalars[..<cut])))
            inputs.append(String(String.UnicodeScalarView(scalars[cut...])))
        }

        for input in inputs {
            let inert = TerminalHistorySerializer.inert(input)
            #expect(Self.isInert(inert), "\(input.debugDescription) → \(inert.debugDescription)")
            // Bounded small enough to cut through rows and sequences.
            if let replay = TerminalHistorySerializer.replayable(input, maxLines: 3, maxBytes: 40) {
                #expect(Self.isInert(replay), "\(input.debugDescription) → \(replay.debugDescription)")
                #expect(replay.utf8.count <= 40)
                #expect(replay.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).count <= 3)
            }
        }
    }

    @Test func textAndColourSurviveTheSanitizer() throws {
        let history = "$ make\r\n\u{1b}[1;31merror\u{1b}[0m:\tline 3\r\n\u{1b}[38;2;1;2;3m日本語\u{1b}[m"
        #expect(TerminalHistorySerializer.replayable(history) == history)
        // The reviewer's clipboard write: gone, the text around it kept.
        let hostile = "a\u{1b}]52;c;Q0xJUC1TRUNSRVQ=\u{07}b\u{1b}[6nc\u{1b}]8;;https://x\u{07}d\u{1b}]8;;\u{07}"
        #expect(TerminalHistorySerializer.replayable(hostile) == "abcd")
        // An attribute left on is reset before the divider.
        #expect(TerminalHistorySerializer.replayable("\u{1b}[8mhidden") == "\u{1b}[8mhidden\u{1b}[0m")
        #expect(TerminalHistorySerializer.replayable("\u{1b}]0;only a title\u{07}") == nil)
    }

    /// The bounds hold on the way in, whatever wrote the file.
    @Test func loadingMakesEveryEntryInertAndBounded() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let store = TerminalHistoryStore(paths: temporary.paths)
        let longLine = String(repeating: "x", count: TerminalHistorySerializer.persistedByteLimit + 10)
        try store.save([
            "rows": (1...600).map { "row \($0)" }.joined(separator: "\r\n"),
            "wide": "start\r\n" + longLine,
            "clip": "\u{1b}]52;c;Q0xJUC1TRUNSRVQ=\u{07}$ ls",
            "empty": "\u{1b}[6n",
        ])
        let loaded = store.load()
        #expect(Set(loaded.keys) == ["rows", "wide", "clip"], "nothing left to replay is no entry")
        let rows = try #require(loaded["rows"]).components(separatedBy: "\r\n")
        #expect(rows.count == TerminalHistorySerializer.persistedLineLimit)
        #expect(rows.last == "row 600")
        let wide = try #require(loaded["wide"])
        #expect(wide.utf8.count <= TerminalHistorySerializer.persistedByteLimit)
        #expect(!wide.hasPrefix("start"), "the tail of the long row, not the row before it")
        #expect(loaded["clip"] == "$ ls")
    }

    /// Opt-in with `WORKSPACE_MODEL_LARGE=1`: the file is padded past the
    /// store's limit — 64 MB — and the tests delete nothing, so each run
    /// would leave that much behind in the temporary directory.
    @Test(.enabled("WORKSPACE_MODEL_LARGE=1 asks for the oversized history file") {
        ProcessInfo.processInfo.environment["WORKSPACE_MODEL_LARGE"] == "1"
    })
    func anOversizedFileIsNotRead() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let store = TerminalHistoryStore(paths: temporary.paths)
        try store.save(["A": "kept"])
        #expect(store.load() == ["A": "kept"])
        // Valid JSON, padded past the limit with whitespace.
        let handle = try FileHandle(forWritingTo: store.fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0x20, count: TerminalHistoryStore.maximumFileSize))
        try handle.close()
        #expect(store.load().isEmpty)
    }

    /// A store kept in a dotfiles checkout stays a link, and the file it
    /// points to gets the new contents, privately.
    @Test func aSymlinkedStoreIsWrittenThroughTheLink() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let store = TerminalHistoryStore(paths: temporary.paths)
        let dotfiles = temporary.root.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        let target = dotfiles.appendingPathComponent("history.json")
        try Data("{}".utf8).write(to: target)
        try AppPaths.createDirectory(at: temporary.paths.stateDirectory)
        // Relative, as `ln -s` usually makes one.
        try FileManager.default.createSymbolicLink(atPath: store.fileURL.path, withDestinationPath: "../../dotfiles/history.json")

        try store.save(["A": "one"])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: store.fileURL.path) == "../../dotfiles/history.json")
        #expect(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: target)) == ["A": "one"])
        #expect(try permissions(of: target) == 0o600)
        #expect(store.load() == ["A": "one"])

        // Nothing to keep empties the target rather than removing the link.
        try store.save([:])
        #expect(PrivateFile.isSymbolicLink(store.fileURL))
        #expect(store.load().isEmpty)

        // A dangling link is written through too, creating its target.
        #expect(unlink(target.path) == 0)
        try store.save(["B": "two"])
        #expect(PrivateFile.isSymbolicLink(store.fileURL))
        #expect(store.load() == ["B": "two"])
    }
}

/// A small seeded generator, so the hostile inputs are the same every run.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var value = state
        value = (value ^ (value >> 30)) &* 0xbf58_476d_1ce4_e5b9
        value = (value ^ (value >> 27)) &* 0x94d0_49bb_1331_11eb
        return value ^ (value >> 31)
    }
}
