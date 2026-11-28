//
//  TreeRemovalScanTests.swift
//  TerminalLinux
//

import Foundation
import Testing

/// Nothing the tests or the checks run removes a directory tree: a test's
/// files are left in `/tmp`, and at most one named file or one emptied
/// directory is taken away (`ScratchDirectory`). Read from the source, as
/// `ChildProcessSignalsTests` reads launches: the removal that matters is the
/// one a new helper brings in, and no test of it would run it on purpose.
struct TreeRemovalScanTests {
    /// The trees scanned, from the repository's root: the Linux tests (their
    /// shared `GtkTestSupport` among them), the check executables and the
    /// support they share — the app's own `--shell-check` lives in
    /// `terminal-linux-check` — the app itself, its entry point and the host
    /// library the checks drive, and every TerminalCore test — upstream's
    /// helpers (`FixtureRepository`, `TemporaryDirectories`) too, since they
    /// run here whenever the Core suite does. Their macOS removal sits in
    /// `ScratchCleanup`'s non-Linux branch, which `removalLines` leaves out.
    static let scanned = [
        "TerminalLinux/Tests",
        "TerminalLinux/Sources/shell-sessions-check",
        "TerminalLinux/Sources/pane-pointer-check",
        "TerminalLinux/Sources/pane-clipboard-check",
        "TerminalLinux/Sources/pane-gl-renderer-check",
        "TerminalLinux/Sources/terminal-linux-check",
        "TerminalLinux/Sources/CheckSupport",
        "TerminalLinux/Sources/terminal-linux",
        "TerminalLinux/Sources/TerminalApp",
        "TerminalLinux/Sources/process-replacement-probe",
        "TerminalCore/Tests",
    ]

    /// Calls that remove a tree, or walk one removing: Foundation's
    /// `removeItem`, the `*at` removals a walk is made of, the C library's
    /// walkers, and `rm` handed `-r` or `-f` as a program's arguments.
    static let removals = [
        #"removeItem\("#, #"unlinkat\("#, #"AT_REMOVEDIR"#, #"\bnftw\("#, #"\bfts_open\("#,
        #""rm"\s*,\s*"-[A-Za-z]*[rRf]"#, #""-delete""#,
    ]

    @Test func noTestOrCheckRemovesATree() throws {
        // …/TerminalLinux/Tests/WorkspaceModelTests/this file.
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        var found: [String] = []
        var files = 0
        for entry in Self.scanned {
            let root = repository.appendingPathComponent(entry)
            var paths: [String] = []
            if entry.hasSuffix(".swift") {
                paths = [entry]
            } else {
                let walker = try #require(FileManager.default.enumerator(atPath: root.path), "no \(root.path)")
                for case let file as String in walker where file.hasSuffix(".swift") { paths.append("\(entry)/\(file)") }
            }
            // This file names every pattern it looks for.
            for path in paths where !path.hasSuffix("/TreeRemovalScanTests.swift") {
                guard let text = try? String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8)
                else { continue }
                files += 1
                found += Self.removalLines(in: text).map { "\(path):\($0)" }
            }
        }
        #expect(files > 150, "scanned only \(files) files")
        #expect(found.isEmpty, "tree removals in tests or checks:\n\(found.joined(separator: "\n"))")
    }

    /// The scan has to see a walk's removals, or the test above proves
    /// nothing.
    @Test func theScanFindsARemovalAndSkipsCommentsAndOneFile() {
        let text = """
            try FileManager.default.removeItem(at: root)
            // removeItem( in a comment
            unlink(path)
            if !childEmptied || unlinkat(descriptor, name, AT_REMOVEDIR) != 0 { emptied = false }
            process.arguments = ["rm", "-rf", directory]
            try repo.git("rm", "-q", "docs/remove.txt")
            rmdir(path)
            """
        #expect(Self.removalLines(in: text) == [1, 4, 5])
    }

    /// What a Linux build leaves out never runs here, so only that is
    /// skipped: a removal in `os(Linux)`'s own branch, or behind any other
    /// condition, is still found.
    @Test func theScanSkipsOnlyWhatLinuxDoesNotCompile() {
        let text = """
            #if os(Linux)
            unlink(url.path)
            #else
            try? FileManager.default.removeItem(at: url)
            #endif
            #if !os(Linux)
            try FileManager.default.removeItem(at: root)
            #else
            try FileManager.default.removeItem(at: root)
            #endif
            #if canImport(Darwin)
            try FileManager.default.removeItem(at: root)
            #elseif os(Linux)
            try FileManager.default.removeItem(at: root)
            #endif
            #if os(Linux)
                #if DEBUG
                try FileManager.default.removeItem(at: root)
                #endif
            #elseif os(macOS)
            try FileManager.default.removeItem(at: root)
            #endif
            try FileManager.default.removeItem(at: root)
            """
        #expect(Self.removalLines(in: text) == [9, 12, 14, 18, 23])
    }

    /// The 1-based lines of `text` that remove a tree, outside `//` and
    /// `///` comments and outside the branches a Linux build leaves out.
    static func removalLines(in text: String) -> [Int] {
        var branches = CompiledBranches()
        return text.components(separatedBy: "\n").enumerated().compactMap { index, line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//"), !branches.read(trimmed) else { return nil }
            let code = line.components(separatedBy: " // ").first ?? line
            let removes = removals.contains { code.range(of: $0, options: .regularExpression) != nil }
            return removes ? index + 1 : nil
        }
    }

    /// Follows `#if` … `#endif` well enough to tell code a Linux build
    /// certainly leaves out. Only `os(Linux)` and `!os(Linux)` are decided;
    /// any other condition may hold here, so its branches are read.
    private struct CompiledBranches {
        private struct Level {
            /// The branch being read is not in a Linux build.
            var skipped: Bool
            /// A branch before this one is certainly in a Linux build, so
            /// every later one is not.
            var linuxTaken: Bool
            /// A branch before this one may be in a Linux build.
            var linuxMayHaveTaken: Bool
        }

        private var levels: [Level] = []

        /// Takes in one trimmed line; whether it is a directive or sits in a
        /// branch a Linux build leaves out.
        mutating func read(_ line: String) -> Bool {
            let words = line.split(separator: " ", maxSplits: 1)
            let directive = words.first.map(String.init) ?? ""
            let condition = words.count > 1 ? words[1].trimmingCharacters(in: .whitespaces) : ""
            switch directive {
            case "#if":
                switch condition {
                case "os(Linux)": levels.append(Level(skipped: false, linuxTaken: true, linuxMayHaveTaken: true))
                case "!os(Linux)": levels.append(Level(skipped: true, linuxTaken: false, linuxMayHaveTaken: false))
                default: levels.append(Level(skipped: false, linuxTaken: false, linuxMayHaveTaken: true))
                }
                return true
            case "#elseif":
                guard var level = levels.popLast() else { return true }
                if level.linuxTaken {
                    level.skipped = true
                } else if condition == "os(Linux)" {
                    level = Level(skipped: false, linuxTaken: !level.linuxMayHaveTaken, linuxMayHaveTaken: true)
                } else {
                    level = Level(skipped: false, linuxTaken: false, linuxMayHaveTaken: true)
                }
                levels.append(level)
                return true
            case "#else":
                guard var level = levels.popLast() else { return true }
                level.skipped = level.linuxTaken
                levels.append(level)
                return true
            case "#endif":
                _ = levels.popLast()
                return true
            default:
                return levels.contains { $0.skipped }
            }
        }
    }
}
