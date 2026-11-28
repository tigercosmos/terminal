//
//  AutomationBridge.swift
//  TerminalLinux
//
//  The Linux form of TerminalCore's `TerminalCLIAutomation.Bridge` at c8401e4.
//

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import TerminalCore
import WorkspaceModel

/// What an armed debug build leaves in its private runtime directory so a
/// driver that is not running inside one of its panes — an end-to-end check,
/// a script — can still reach it: the socket and the driver secret.
///
/// macOS's debug bridge (`TerminalCLIAutomation.Bridge`) does the same in
/// the app's own 0700 directory, and on the same reasoning: it gives away no
/// more than any process running as this user could take anyway, and only
/// when the app was launched with `TERMINAL_AUTOMATION=1` in a debug build.
/// Off by default because the driver secret is not project-scoped: a program
/// in one pane that read it could act on every project. A release build
/// never writes one.
public nonisolated struct AutomationBridge: Codable, Equatable, Sendable {
    public var version = 1
    public var pid: Int32
    public var socket: String
    public var token: String
    public var bundle: String
    /// When process `pid` started, as `startTime(of:)` reads it — what tells
    /// the app that wrote this bridge from a process that got its PID after
    /// a crash. Nil when it could not be read, or in a bridge written before
    /// it existed, which still decodes — and is never live (`isLive`).
    public var startTime: UInt64?

    /// - Parameters:
    ///   - bundle: the app ID. `AppPaths.applicationID` rather than
    ///     `TerminalCLIProtocol.bundleIdentifier`, which is main-actor state;
    ///     on Linux the two are the same string, since no executable has a
    ///     bundle identifier and the protocol falls back to the app ID.
    ///   - startTime: when `pid` started; the other initializer reads it.
    public init(pid: Int32, socket: String, token: String, bundle: String = AppPaths.applicationID, startTime: UInt64?) {
        self.pid = pid
        self.socket = socket
        self.token = token
        self.bundle = bundle
        self.startTime = startTime
    }

    /// The bridge of process `pid` as running now: its start time read
    /// from the system.
    public init(pid: Int32, socket: String, token: String, bundle: String = AppPaths.applicationID) {
        self.init(pid: pid, socket: socket, token: token, bundle: bundle, startTime: Self.startTime(of: pid))
    }

    /// Whether the app that wrote this bridge is still running: its PID is
    /// alive and that process started when the bridge says it did.
    /// `kill(pid, 0)` alone is not enough — after a crash the PID can be
    /// reused by anything, and the dead app's bridge would look live. So a
    /// bridge that does not say when its app started proves nothing and is
    /// never live: every app that writes one now records the time, and one
    /// left from before could name any process that took its PID since.
    public var isLive: Bool {
        guard let startTime, AutomationRuntimeDirectory.isAlive(pid) else { return false }
        return Self.startTime(of: pid) == startTime
    }

    /// When process `pid` started, in clock ticks after boot
    /// (`processStartTicks`). Nil when the process is gone or the file is
    /// not what it should be.
    public static func startTime(of pid: Int32) -> UInt64? {
        processStartTicks(pid: pid)
    }

    /// The most a bridge file can be; anything larger is not one.
    static let maximumBytes = 16 * 1024

    /// Writes the bridge 0600 from its first byte, through a temporary name
    /// and a rename, so a reader sees a whole file or none.
    public func write(to url: URL) throws {
        let data = try JSONEncoder().encode(self)
        let temporary = url.path + ".partial"
        unlink(temporary)
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw AutomationError.posix("open \(temporary)", errno) }
        let written = data.withUnsafeBytes { Glibc.write(descriptor, $0.baseAddress, $0.count) }
        close(descriptor)
        guard written == data.count else {
            unlink(temporary)
            throw AutomationError.posix("write \(temporary)", errno)
        }
        guard rename(temporary, url.path) == 0 else {
            unlink(temporary)
            throw AutomationError.posix("rename \(url.path)", errno)
        }
    }

    /// The bridge at `url` if it is one this user's app wrote: a regular
    /// file — not a link — owned by this user, readable by nobody else,
    /// small, for this app ID, and naming a socket in the same directory.
    public static func read(at url: URL, uid: uid_t = geteuid()) -> AutomationBridge? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == uid,
              info.st_mode & 0o077 == 0, info.st_size <= maximumBytes,
              let data = FileManager.default.contents(atPath: url.path),
              let bridge = try? JSONDecoder().decode(AutomationBridge.self, from: data),
              bridge.version == 1, bridge.bundle == AppPaths.applicationID,
              URL(fileURLWithPath: bridge.socket).deletingLastPathComponent().standardizedFileURL.path
                == url.deletingLastPathComponent().standardizedFileURL.path
        else { return nil }
        return bridge
    }

    /// Why no bridge could be chosen.
    public enum DiscoveryFailure: Error, Equatable {
        /// No armed app of this user is running.
        case none
        /// Several are; `TERMINAL_AUTOMATION_PID` has to say which.
        case ambiguous([Int32])
    }

    /// The bridge of the armed app this user is running, from the runtime
    /// directory the environment names: the one `TERMINAL_AUTOMATION_PID`
    /// names, else the only one alive.
    public static func discover(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Result<AutomationBridge, DiscoveryFailure> {
        let directory = AutomationRuntimeDirectory.location(paths: AppPaths(environment: environment))
        guard directory.isPrivate() else { return .failure(.none) }
        if let wanted = environment[AutomationEnvironment.instance].flatMap(Int32.init) {
            guard let bridge = read(at: directory.bridgeURL(pid: wanted)), bridge.pid == wanted, bridge.isLive
            else { return .failure(.none) }
            return .success(bridge)
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.url.path)) ?? []
        let live = names.compactMap { name -> AutomationBridge? in
            guard let (pid, kind) = AutomationRuntimeDirectory.entry(named: name), kind == .bridge,
                  let bridge = read(at: directory.bridgeURL(pid: pid)), bridge.pid == pid, bridge.isLive
            else { return nil }
            return bridge
        }
        guard let first = live.first else { return .failure(.none) }
        guard live.count == 1 else { return .failure(.ambiguous(live.map(\.pid).sorted())) }
        return .success(first)
    }
}
