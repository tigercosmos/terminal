//
//  TestGit.swift
//  TerminalLinux
//

import Foundation
import TerminalCore

/// Git as the tests run it themselves, to build the repositories they test
/// against: `/usr/bin/git`, never the user's or the system's configuration,
/// never a prompt, untranslated output, and nothing on standard input.
public nonisolated enum TestGit {
    /// No global or system configuration, and not the attributes and ignore
    /// file Git reads from `~/.config/git` even without a global one. Safe
    /// in the process environment too (`TestIsolation.isolateGit`), where
    /// the models' Git inherits it.
    public static let configuration: [String: String] = [
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_COUNT": "2",
        "GIT_CONFIG_KEY_0": "core.attributesFile",
        "GIT_CONFIG_VALUE_0": "/dev/null",
        "GIT_CONFIG_KEY_1": "core.excludesFile",
        "GIT_CONFIG_VALUE_1": "/dev/null",
    ]

    /// `configuration`, plus what only the tests' own Git gets: no terminal
    /// prompt, and the C locale, so what a test reads back is untranslated.
    /// Not for the process environment: GTK would take the locale.
    public static let environment: [String: String] = configuration.merging([
        "GIT_TERMINAL_PROMPT": "0",
        "LC_ALL": "C",
    ]) { _, new in new }

    /// Runs git with `arguments` in `directory`, `environment` over the
    /// process's, and returns its standard output as it is. Throws when git
    /// cannot start, or exits unsuccessfully unless `allowFailure`; the
    /// error says what git wrote to standard error.
    @discardableResult
    public static func run(_ arguments: [String], in directory: String, allowFailure: Bool = false) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        try process.runWithDefaultSignals()
        // Standard error drained beside standard output, so neither pipe
        // fills while the other is read.
        nonisolated(unsafe) var errorData = Data()
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            errorData = errors.fileHandleForReading.readDataToEndOfFile()
            drained.signal()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        drained.wait()
        process.waitUntilExit()
        guard allowFailure || process.terminationStatus == 0 else {
            throw TestGitFailure(
                arguments: arguments, status: process.terminationStatus,
                errorOutput: String(decoding: errorData, as: UTF8.self)
            )
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// A test's Git that exited unsuccessfully.
public nonisolated struct TestGitFailure: Error, CustomStringConvertible {
    public let arguments: [String]
    public let status: Int32
    public let errorOutput: String

    public var description: String {
        "git \(arguments.joined(separator: " ")) exited \(status): \(errorOutput.trimmingCharacters(in: .whitespacesAndNewlines))"
    }
}

/// A throwaway repository a test builds: its identity set locally and
/// signing off, every Git it runs through `TestGit`. Never removed — the
/// tests delete nothing — like the `ScratchDirectory` it is made in.
///
/// `make` keeps the process's Git off the user's configuration first
/// (`TestIsolation.isolateGit`): the models run Git in what it makes.
public nonisolated struct ScratchRepository {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// A new repository on `main` at `base/name`, optionally with a first
    /// commit of a `README.md`.
    public static func make(in base: URL, name: String = "repo", initialCommit: Bool = false) throws -> ScratchRepository {
        TestIsolation.isolateGit()
        let repository = ScratchRepository(root: base.appendingPathComponent(name, isDirectory: true))
        try FileManager.default.createDirectory(at: repository.root, withIntermediateDirectories: true)
        try repository.git("init", "-q", "-b", "main")
        try repository.configure()
        if initialCommit {
            try repository.write("README.md", "hello\n")
            try repository.commit("Initial commit")
        }
        return repository
    }

    /// A new repository on `main`, `repo` in a fresh `ScratchDirectory` of
    /// its own — beside the directory's marker, never around it, so Git
    /// does not see the marker.
    public static func make(prefix: String, initialCommit: Bool = false) throws -> ScratchRepository {
        try make(in: ScratchDirectory.make(prefix: prefix), initialCommit: initialCommit)
    }

    /// A bare repository on `main` at `base/name`, to push to and fetch from.
    public static func bare(in base: URL, name: String = "remote.git") throws -> ScratchRepository {
        let repository = ScratchRepository(root: base.appendingPathComponent(name, isDirectory: true))
        try FileManager.default.createDirectory(at: repository.root, withIntermediateDirectories: true)
        try repository.git("init", "-q", "--bare", "-b", "main")
        return repository
    }

    public var path: String { root.path }

    /// The repository as the models name one.
    public var directory: GitDirectory { GitDirectory(root.path) }

    /// The identity commits are made with, and no signing.
    public func configure(name: String = "Test Author", email: String = "author@example.invalid") throws {
        try git("config", "user.name", name)
        try git("config", "user.email", email)
        try git("config", "commit.gpgsign", "false")
    }

    public func file(_ name: String) -> String { root.appendingPathComponent(name).path }

    /// Writes `text` to `name`, making the directories it is in.
    public func write(_ name: String, _ text: String) throws {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: false, encoding: .utf8)
    }

    public func read(_ name: String) throws -> String { try String(contentsOfFile: file(name), encoding: .utf8) }

    public func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: file(name)) }

    /// Git's standard output, trimmed of the whitespace around it.
    @discardableResult
    public func git(_ arguments: String...) throws -> String { try git(arguments) }

    @discardableResult
    public func git(_ arguments: [String], allowFailure: Bool = false) throws -> String {
        try TestGit.run(arguments, in: path, allowFailure: allowFailure).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Commits everything, returning the new commit's hash.
    @discardableResult
    public func commit(_ message: String) throws -> String {
        try git("add", "-A")
        try git("commit", "-q", "-m", message)
        return try git("rev-parse", "HEAD")
    }
}
