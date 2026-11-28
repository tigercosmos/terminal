//
//  TestIsolation.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation

/// Keeps a test process off the user's own configuration: Git's, and the
/// home and XDG directories GTK, fontconfig and the models read and write.
/// Set in the process environment, once, before the first Git or GTK call —
/// the models' Git (`GitCommand`) passes the process environment on, so this
/// covers their Git as well as the tests' own (`TestGit`).
public nonisolated enum TestIsolation {
    /// Git's own variables only: no global or system configuration, and not
    /// the attributes and ignore file Git reads from `~/.config/git` even
    /// then. For a target whose tests read the home and XDG directories the
    /// app resolves, and so must leave them as they are.
    public static func isolateGit() { _ = gitIsIsolated }

    /// Everything: Git as `isolateGit`, `HOME` and `XDG_{CONFIG,CACHE,DATA,STATE}_HOME`
    /// in a fresh `ScratchDirectory` (`home`, `config`, `cache`, `data`,
    /// `state` in it), and no askpass program a credential prompt could
    /// reach. The first call makes the directory and sets the variables;
    /// every later one, whatever its `prefix`, returns the same base.
    @discardableResult
    public static func prepare(prefix: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let base { return base }
        isolateGit()
        let made = ScratchDirectory.make(prefix: prefix).path
        for (variable, name) in [("HOME", "home"), ("XDG_CONFIG_HOME", "config"), ("XDG_CACHE_HOME", "cache"),
                                 ("XDG_DATA_HOME", "data"), ("XDG_STATE_HOME", "state")] {
            let directory = made + "/" + name
            try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            setenv(variable, directory, 1)
        }
        unsetenv("SSH_ASKPASS")
        unsetenv("GIT_ASKPASS")
        base = made
        return made
    }

    /// The freedesktop Trash under `prepare`'s data directory, where
    /// `FileManager.trashItem` moves a file (it follows `XDG_DATA_HOME`).
    public static func trashFiles(in base: String) -> String { base + "/data/Trash/files" }

    private static let gitIsIsolated: Bool = {
        for (variable, value) in TestGit.configuration { setenv(variable, value, 1) }
        return true
    }()

    private static let lock = NSLock()
    nonisolated(unsafe) private static var base: String?
}
