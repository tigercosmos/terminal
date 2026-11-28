//
//  AppPaths.swift
//  TerminalLinux
//

import Foundation
import TerminalCore

/// Who the app is to the desktop, and where it keeps what it writes.
///
/// One value, resolved once from the environment at launch and passed to
/// whoever reads or writes a file: settings, the session snapshot and
/// scrollback history, the `.desktop` installer, and the automation socket.
/// Nobody else should spell a path.
///
/// Directories follow the XDG Base Directory specification
/// (https://specifications.freedesktop.org/basedir-spec/latest/): a variable
/// that is unset, empty, or not absolute is ignored and its default used —
/// TerminalCore's `UserDirectories`, the one resolution the app, the Trash
/// and a terminal's launch share. The type only computes paths; it creates
/// nothing, so a caller that writes must create the directory first
/// (`createDirectory(at:)` below, which uses 0700).
public nonisolated struct AppPaths: Equatable, Sendable {
    /// The GApplication ID, which is also the `.desktop` file's basename.
    /// GNOME Shell drops a notification from an app whose `<id>.desktop` it
    /// cannot find, so the two must agree. The same string is the CLI
    /// protocol's fallback bundle identifier in TerminalCore
    /// (`TerminalCLIProtocol.bundleIdentifier`), which keeps one name for the
    /// app on both platforms.
    public static let applicationID = "com.github.tigercosmos.terminal"

    /// The directory name under each XDG base. Matches the macOS settings
    /// file's directory, so `~/.config/terminal/config.toml` is the same path
    /// on both.
    public static let directoryName = "terminal"

    /// `$XDG_CONFIG_HOME/terminal`: user-edited configuration.
    public let configDirectory: URL
    /// `$XDG_STATE_HOME/terminal`: what the app writes for itself and would
    /// want back after a restart — the session snapshot and the scrollback
    /// history. State rather than data because losing it costs a layout, not
    /// a document (the spec's own example of state is history).
    public let stateDirectory: URL
    /// `$XDG_CACHE_HOME/terminal`: anything that can be rebuilt, such as a
    /// file index or generated editor style schemes.
    public let cacheDirectory: URL
    /// `$XDG_DATA_HOME`, not under `terminal/`: the base the `.desktop` file
    /// is installed below.
    public let dataHome: URL
    /// `$XDG_RUNTIME_DIR/terminal`, or nil when the session has no runtime
    /// directory (a bare ssh login, a container). The automation socket lives
    /// here; with no runtime directory the caller decides whether to fall
    /// back to a private directory it creates and checks itself.
    public let runtimeDirectory: URL?

    /// Resolves every path from `environment`, `ProcessInfo`'s by default.
    /// `home` is the fallback base for the XDG defaults; by default the home
    /// `environment` names (`home(environment:)`).
    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String? = nil
    ) {
        let home = home ?? Self.home(environment: environment)
        func base(_ base: UserDirectories.Base) -> URL {
            URL(fileURLWithPath: UserDirectories.directory(base, environment: environment, home: home), isDirectory: true)
        }
        configDirectory = base(.config).appendingPathComponent(Self.directoryName, isDirectory: true)
        stateDirectory = base(.state).appendingPathComponent(Self.directoryName, isDirectory: true)
        cacheDirectory = base(.cache).appendingPathComponent(Self.directoryName, isDirectory: true)
        dataHome = base(.data)
        runtimeDirectory = UserDirectories.runtimeDirectory(environment: environment)
            .map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(Self.directoryName, isDirectory: true) }
    }

    /// The settings file, in the macOS app's own TOML format. Read and
    /// written by the `AppSettings` port.
    public var settingsFile: URL {
        configDirectory.appendingPathComponent("config.toml")
    }

    /// The window snapshots, `{"windows": [SessionSnapshot]}` as JSON — the
    /// same bytes macOS keeps under the `sessionSnapshot` defaults key. See
    /// `SessionSnapshotFile`.
    public var sessionSnapshotFile: URL {
        stateDirectory.appendingPathComponent("session-snapshot.json")
    }

    /// The browser pane's cookies, site storage and other website data:
    /// `$XDG_DATA_HOME/terminal/browser`. Kept between launches, as macOS's
    /// browser keeps them in its default website data store — and nowhere
    /// else: WebKit is told this directory and `browserCacheDirectory`.
    public var browserDataDirectory: URL {
        dataHome.appendingPathComponent(Self.directoryName, isDirectory: true)
            .appendingPathComponent("browser", isDirectory: true)
    }

    /// The browser's HTTP cache, which can be rebuilt:
    /// `$XDG_CACHE_HOME/terminal/browser`.
    public var browserCacheDirectory: URL {
        cacheDirectory.appendingPathComponent("browser", isDirectory: true)
    }

    /// Where a snapshot that could not be read is moved at startup, so the
    /// next save does not destroy it — it may be a newer app's format, or
    /// recoverable by hand. Only the latest one is kept.
    public var unreadableSessionSnapshotFile: URL {
        stateDirectory.appendingPathComponent("session-snapshot.json.unreadable")
    }

    /// Where a snapshot that reads but holds nothing this build can show —
    /// a newer build's panes, say — is moved at startup, for the same
    /// reason. Only the latest one is kept; this build never writes such a
    /// snapshot itself, so one is not replaced by the next launch's.
    public var unrestorableSessionSnapshotFile: URL {
        stateDirectory.appendingPathComponent("session-snapshot.json.unrestorable")
    }

    /// Scrollback saved for restore, keyed by a pane snapshot's
    /// `historyKey`. The macOS name for the same file; written 0600 by the
    /// `TerminalHistoryStore` port.
    public var terminalHistoryFile: URL {
        stateDirectory.appendingPathComponent("terminal-history.json")
    }

    /// The scrollback a snapshot moved to `unreadableSessionSnapshotFile`
    /// pointed into, moved beside it so that restoring it by hand finds its
    /// scrollback too. Replaced along with it.
    public var unreadableTerminalHistoryFile: URL {
        stateDirectory.appendingPathComponent("terminal-history.json.unreadable")
    }

    /// The same for `unrestorableSessionSnapshotFile`.
    public var unrestorableTerminalHistoryFile: URL {
        stateDirectory.appendingPathComponent("terminal-history.json.unrestorable")
    }

    /// Where a history file that could not be read or decoded is moved at
    /// startup, beside a snapshot that restored without it, so the next
    /// save does not destroy what may be recoverable by hand. Only the
    /// latest one is kept. Its own name rather than `.unreadable`, which
    /// belongs to an unreadable snapshot's scrollback.
    public var damagedTerminalHistoryFile: URL {
        stateDirectory.appendingPathComponent("terminal-history.json.damaged")
    }

    /// Where `make install` puts the desktop entry.
    public var desktopFile: URL {
        dataHome.appendingPathComponent("applications", isDirectory: true)
            .appendingPathComponent("\(Self.applicationID).desktop")
    }

    /// The automation socket for the app process `pid`, or nil without a
    /// runtime directory. One per process, as on macOS, so a second instance
    /// started by hand cannot take over the first one's socket.
    public func automationSocket(pid: Int32) -> URL? {
        runtimeDirectory?.appendingPathComponent("automation-\(pid).sock")
    }

    /// Creates `directory` and any missing parents with mode 0700 — private,
    /// because snapshots and history hold paths and terminal output.
    public static func createDirectory(at directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    /// The user's home directory: `$HOME` when it is an absolute path, the
    /// password database's entry otherwise — what GLib, the XDG directories
    /// and the user's own shell go by (TerminalCore's `UserDirectories`).
    /// What the app's pieces ask; everything that needs the home takes it
    /// from here or from a caller that did.
    ///
    /// Not Foundation's `homeDirectoryForCurrentUser` or `NSHomeDirectory()`:
    /// on Linux both read the password database and ignore `$HOME`, so a run
    /// under a throwaway `HOME` — a check, a test, a person trying something
    /// out — would still start its terminals in, and write agent links into,
    /// the real home.
    public static func home(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        UserDirectories.home(environment: environment)
    }

    /// `home(environment:)` as a directory URL.
    public static func homeURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        URL(fileURLWithPath: home(environment: environment), isDirectory: true)
    }
}
