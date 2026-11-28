//
//  AutomationRuntimeDirectory.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import WorkspaceModel

/// The private directory the automation socket lives in, and the names of
/// what each app process keeps there:
///
///     $XDG_RUNTIME_DIR/terminal/          0700, owned by the user
///         automation-<pid>.sock           0600, the socket
///         automation-<pid>.json           0600, the driver bridge (armed debug builds only)
///         bin-<pid>/terminal              a symlink to the `terminal` command
///
/// One set per process, named by PID, as on macOS (which puts the socket at
/// `/tmp/terminal-<uid>-<pid>-<nonce>.sock`): a second instance started by
/// hand never takes over the first one's. Names are the only thing stale
/// entries are recognized by, so cleanup never removes anything this scheme
/// did not name.
///
/// The directory is the boundary that matters. The socket's own mode is set
/// after `bind`, and a Unix socket's mode is not enforced the same way on
/// every system; a 0700 directory owned by the user is, so nothing of
/// another user's reaches the socket at all. The peer-credential check in
/// `AutomationSocketServer` is the second fence.
///
/// `nonisolated`: the command reads it with no main actor in sight, and
/// the service prepares it before anything else runs.
public nonisolated struct AutomationRuntimeDirectory: Equatable, Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// `$XDG_RUNTIME_DIR/terminal`, or with no runtime directory a private
    /// `/tmp/terminal-<uid>` — the fallback `AppPaths` leaves to its
    /// caller. A bare ssh login or a container has no runtime directory, and
    /// `/tmp` is where macOS keeps the socket anyway; the checks in
    /// `prepare()` are what make a shared parent safe.
    public static func location(paths: AppPaths, uid: uid_t = geteuid()) -> AutomationRuntimeDirectory {
        if let runtime = paths.runtimeDirectory { return AutomationRuntimeDirectory(url: runtime) }
        return AutomationRuntimeDirectory(
            url: URL(fileURLWithPath: "/tmp", isDirectory: true)
                .appendingPathComponent("\(AppPaths.directoryName)-\(uid)", isDirectory: true)
        )
    }

    // MARK: - Names

    public func socketURL(pid: Int32) -> URL {
        url.appendingPathComponent("automation-\(pid).sock")
    }

    public func bridgeURL(pid: Int32) -> URL {
        url.appendingPathComponent("automation-\(pid).json")
    }

    public func binDirectory(pid: Int32) -> URL {
        url.appendingPathComponent("bin-\(pid)", isDirectory: true)
    }

    /// The PID an entry of this directory belongs to, and what it is; nil
    /// for any name this scheme did not make. Digits only, so
    /// `automation-12x.sock` or `automation-.sock` is never taken for one.
    public static func entry(named name: String) -> (pid: Int32, kind: EntryKind)? {
        for kind in EntryKind.allCases {
            guard name.hasPrefix(kind.prefix), name.hasSuffix(kind.suffix),
                  name.count > kind.prefix.count + kind.suffix.count else { continue }
            let digits = name.dropFirst(kind.prefix.count).dropLast(kind.suffix.count)
            guard digits.allSatisfy({ $0.isASCII && $0.isNumber }), let pid = Int32(digits), pid > 0
            else { return nil }
            return (pid, kind)
        }
        return nil
    }

    public enum EntryKind: CaseIterable, Sendable {
        case socket
        case bridge
        case bin

        var prefix: String {
            switch self {
            case .socket, .bridge: "automation-"
            case .bin: "bin-"
            }
        }

        var suffix: String {
            switch self {
            case .socket: ".sock"
            case .bridge: ".json"
            case .bin: ""
            }
        }
    }

    // MARK: - Making it safe

    /// Creates the directory with 0700, or checks the one there: a real
    /// directory — not a symlink someone planted — owned by this user. A
    /// directory of ours that is open to others is closed rather than
    /// refused: an older build or a hand-made `mkdir` could have left it so,
    /// and nothing of another user's can be inside one we own and they
    /// could not list after this.
    public func prepare(uid: uid_t = geteuid()) throws {
        let parent = url.deletingLastPathComponent()
        // The runtime directory itself is the session manager's to make;
        // a test or a fallback parent may still need making.
        if !Self.exists(parent) { try Self.makeDirectories(parent) }
        if mkdir(url.path, 0o700) != 0, errno != EEXIST {
            throw AutomationError.posix("mkdir \(url.path)", errno)
        }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw AutomationError.posix("lstat \(url.path)", errno) }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            throw AutomationError.insecure("\(url.path) is not a directory")
        }
        guard info.st_uid == uid else {
            throw AutomationError.insecure("\(url.path) belongs to another user")
        }
        if info.st_mode & 0o077 != 0, chmod(url.path, 0o700) != 0 {
            throw AutomationError.posix("chmod \(url.path)", errno)
        }
    }

    /// Whether the directory is one the command may trust: present, a real
    /// directory, this user's, and closed to everyone else. Read-only — the
    /// command never makes or repairs it.
    public func isPrivate(uid: uid_t = geteuid()) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFDIR && info.st_uid == uid && info.st_mode & 0o077 == 0
    }

    /// Removes what processes that are gone left behind: their sockets,
    /// bridges and `bin-<pid>/terminal` links, each by its exact name and
    /// only when it is the kind of file that name says. A PID that is alive
    /// — this process, another instance — keeps its entries. So does an
    /// unrelated process that got a dead instance's PID, unless that
    /// instance's bridge records when it started and this process started
    /// at another time (`AutomationBridge.isLive`); without a bridge the
    /// entries are only clutter, collected once that process is gone too.
    /// A live PID's bridge that records no start time is never trusted, but
    /// proves nothing either way about the rest: that bridge file alone
    /// goes, by its name, and the PID's socket and link stay.
    ///
    /// Returns the paths removed, for the tests.
    @discardableResult
    public func removeStaleEntries(currentPID: Int32 = getpid()) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return [] }
        var removed: [String] = []
        enum Verdict { case kept, stale, untrustedBridge }
        var verdicts: [Int32: Verdict] = [:]
        func verdict(_ pid: Int32) -> Verdict {
            if let verdict = verdicts[pid] { return verdict }
            var verdict = Verdict.kept
            if !Self.isAlive(pid) {
                verdict = .stale
            } else if let bridge = AutomationBridge.read(at: bridgeURL(pid: pid)), bridge.pid == pid, !bridge.isLive {
                verdict = bridge.startTime == nil ? .untrustedBridge : .stale
            }
            verdicts[pid] = verdict
            return verdict
        }
        for name in names.sorted() {
            guard let (pid, kind) = Self.entry(named: name), pid != currentPID else { continue }
            switch verdict(pid) {
            case .kept: continue
            case .untrustedBridge: guard kind == .bridge else { continue }
            case .stale: break
            }
            let path = url.appendingPathComponent(name).path
            switch kind {
            case .socket:
                if Self.fileType(path) == S_IFSOCK, unlink(path) == 0 { removed.append(path) }
            case .bridge:
                if Self.fileType(path) == S_IFREG, unlink(path) == 0 { removed.append(path) }
            case .bin:
                guard Self.fileType(path) == S_IFDIR else { continue }
                let link = path + "/" + Self.commandName
                if Self.fileType(link) == S_IFLNK, unlink(link) == 0 { removed.append(link) }
                // Only an emptied directory goes; anything else in it is not ours.
                if rmdir(path) == 0 { removed.append(path) }
            }
        }
        return removed
    }

    /// The name a pane's `PATH` finds the command under, as on macOS.
    public static let commandName = "terminal"

    /// Whether `pid` names a live process. EPERM means it exists but is
    /// another user's — alive all the same.
    public static func isAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    static func fileType(_ path: String) -> mode_t? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return info.st_mode & S_IFMT
    }

    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return stat(url.path, &info) == 0
    }

    /// `mkdir -p` with 0700 for every directory it makes.
    private static func makeDirectories(_ url: URL) throws {
        var path = ""
        for component in url.standardizedFileURL.pathComponents where component != "/" {
            path += "/" + component
            if mkdir(path, 0o700) != 0, errno != EEXIST {
                throw AutomationError.posix("mkdir \(path)", errno)
            }
        }
    }
}

/// Why the service could not start, or the command could not find it.
public nonisolated enum AutomationError: Error, CustomStringConvertible, Equatable {
    /// A system call failed: what was being done, and errno.
    case posix(String, Int32)
    /// Something on disk is not what it must be for the socket to be private.
    case insecure(String)

    public var description: String {
        switch self {
        case .posix(let operation, let code): "\(operation): \(String(cString: strerror(code)))"
        case .insecure(let reason): "refusing an unsafe automation directory: \(reason)"
        }
    }
}
