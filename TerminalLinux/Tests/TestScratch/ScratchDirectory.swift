//
//  ScratchDirectory.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation

/// A test's throwaway directory, made fresh and left behind.
///
/// `make` creates the directory with `mkdtemp` directly under `/tmp` and
/// writes a marker into it. Nothing here ever removes a tree, however well
/// guarded: the owner of this workstation wants no recursive deletion
/// anywhere, and a walk is one bind or FUSE mount away from emptying a
/// directory outside the one made. A test's files stay in `/tmp`, which the
/// system clears.
///
/// `remove` takes only what costs nothing to get wrong: the marker, by its
/// exact name, and then the directory itself with `rmdir`, which succeeds
/// only when the test left it empty. Before either it checks that every one
/// of these still holds, and otherwise touches nothing:
///
/// - `make` created it in this process;
/// - it is a directory, not a symlink, and its real path is the one `make`
///   recorded — strictly below `/tmp`, at least two components deep;
/// - its marker is the regular file `make` wrote, with the same contents;
/// - it neither is nor contains `$HOME`, the password database's home, this
///   repository, or `~/.cache/terminal-linux-port`.
///
/// `/tmp` and not `$TMPDIR` or `FileManager.temporaryDirectory`: nothing a
/// removal reaches may be derived from an environment variable.
public nonisolated enum ScratchDirectory {
    /// The marker's name inside every directory `make` creates.
    public static let markerName = ".terminal-test-scratch"
    /// The system's temporary directory, spelled out.
    static let systemTemporary = "/tmp"

    private static let lock = NSLock()
    /// Real path → marker contents, for every directory `make` created.
    nonisolated(unsafe) private static var created: [String: String] = [:]

    /// A fresh `/tmp/<prefix>-XXXXXX`, mode 0700, with its marker in it.
    /// Fails the process rather than hand back a directory it did not make:
    /// a test with no scratch directory has nothing to run in.
    public static func make(prefix: String) -> URL {
        var template = Array("\(systemTemporary)/\(prefix)-XXXXXX".utf8CString)
        let made = template.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress.flatMap { mkdtemp($0) }.map { String(cString: $0) }
        }
        guard let made, let real = realPath(made) else {
            fatalError("ScratchDirectory: mkdtemp under \(systemTemporary) failed: \(String(cString: strerror(errno)))")
        }
        let token = "\(getpid()) \(UUID().uuidString)\n"
        let marker = open("\(real)/\(markerName)", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard marker >= 0 else {
            fatalError("ScratchDirectory: no marker in \(real): \(String(cString: strerror(errno)))")
        }
        let bytes = Array(token.utf8)
        let written = bytes.withUnsafeBytes { write(marker, $0.baseAddress, $0.count) }
        close(marker)
        guard written == bytes.count else { fatalError("ScratchDirectory: the marker in \(real) was not written") }
        lock.lock()
        created[real] = token
        lock.unlock()
        return URL(fileURLWithPath: real, isDirectory: true)
    }

    /// Removes `directory` if it passes every check above and the test left
    /// nothing in it but the marker: the marker by its name, then the
    /// directory by `rmdir`. Otherwise leaves everything as it is, silently —
    /// a directory with files in it is the expected case. Whether the
    /// directory is gone. Called again for one already removed, it does
    /// nothing.
    @discardableResult
    public static func remove(_ directory: URL) -> Bool {
        let path = directory.path
        guard refusal(path) == nil else { return false }
        // `unlink` refuses a directory, so a marker swapped for one stays.
        guard unlink("\(path)/\(markerName)") == 0, rmdir(path) == 0 else { return false }
        lock.lock()
        created[path] = nil
        lock.unlock()
        return true
    }

    /// Why `path` must not be removed, or nil when it may.
    static func refusal(_ path: String) -> String? {
        lock.lock()
        let token = created[path]
        lock.unlock()
        guard let token else { return "not a directory this process made with ScratchDirectory.make" }
        var status = stat()
        guard lstat(path, &status) == 0 else { return "it is gone" }
        guard status.st_mode & S_IFMT == S_IFDIR else { return "not a directory, or a symlink" }
        guard realPath(path) == path else { return "its real path is no longer the one made" }
        let components = path.split(separator: "/")
        guard path.hasPrefix(systemTemporary + "/"), components.count >= 2,
              components.first.map(String.init) == String(systemTemporary.dropFirst())
        else { return "not strictly below \(systemTemporary)" }
        var markerStatus = stat()
        guard lstat("\(path)/\(markerName)", &markerStatus) == 0,
              markerStatus.st_mode & S_IFMT == S_IFREG,
              (try? String(contentsOfFile: "\(path)/\(markerName)", encoding: .utf8)) == token
        else { return "its marker is missing or not the one written" }
        for protected in protectedPaths() where protected == path || protected.hasPrefix(path + "/") {
            return "it holds \(protected)"
        }
        return nil
    }

    /// What no removal may take with it, each as given and resolved.
    static func protectedPaths() -> [String] {
        let environmentHome = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
        var databaseHome: String?
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            databaseHome = String(cString: directory)
        }
        // …/TerminalLinux/Tests/TestScratch/this file.
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().path
        var paths = [environmentHome, databaseHome, repository].compactMap { $0 }
        paths += paths.compactMap { home in home == repository ? nil : home + "/.cache/terminal-linux-port" }
        return paths + paths.compactMap(realPath)
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
