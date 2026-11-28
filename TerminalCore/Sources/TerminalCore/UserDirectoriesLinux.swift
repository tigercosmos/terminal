//
//  UserDirectoriesLinux.swift
//  TerminalCore
//

#if os(Linux)
import Foundation
import Glibc

/// The user's home directory and XDG base directories, resolved one way for
/// everything on Linux that needs them: the app's own files, the Trash, a
/// terminal's starting directory, another program's configuration folder.
///
/// The home is `$HOME` when it is an absolute path, the password database's
/// entry otherwise — what GLib, the XDG directories and the user's own shell
/// go by. Not Foundation's `homeDirectoryForCurrentUser` or
/// `NSHomeDirectory()`: on Linux both read the password database and ignore
/// `$HOME`, so a run under a throwaway `HOME` — a check, a test, a person
/// trying something out — would start its terminals in, trash into, and write
/// agent links under the real home.
///
/// Each base directory follows the XDG Base Directory specification
/// (https://specifications.freedesktop.org/basedir-spec/latest/): a variable
/// that is unset, empty or not absolute is ignored and its default under the
/// home used. Paths only; nothing is created.
public nonisolated enum UserDirectories {
    /// One of the specification's per-user base directories.
    public enum Base: CaseIterable, Sendable {
        case config
        case state
        case cache
        case data

        /// The variable that overrides the base.
        public var variable: String {
            switch self {
            case .config: "XDG_CONFIG_HOME"
            case .state: "XDG_STATE_HOME"
            case .cache: "XDG_CACHE_HOME"
            case .data: "XDG_DATA_HOME"
            }
        }

        /// The default, relative to the home.
        public var defaultPath: String {
            switch self {
            case .config: ".config"
            case .state: ".local/state"
            case .cache: ".cache"
            case .data: ".local/share"
            }
        }
    }

    /// The home: the first absolute `HOME` among `environments`, in order,
    /// else `passwordDatabase`'s answer, else `/`. More than one environment
    /// for a launch that sets its own `HOME` over the process's.
    /// `passwordDatabase` stands in for the database in tests.
    public static func home(
        in environments: [[String: String]],
        passwordDatabase: () -> String? = passwordDatabaseHome
    ) -> String {
        for environment in environments {
            if let home = absolute(environment["HOME"]) { return home }
        }
        return passwordDatabase() ?? "/"
    }

    /// The home `environment` gives, `ProcessInfo`'s by default.
    public static func home(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        passwordDatabase: () -> String? = passwordDatabaseHome
    ) -> String {
        home(in: [environment], passwordDatabase: passwordDatabase)
    }

    /// `base`'s directory: its variable when absolute, else its default under
    /// `home` — by default the home `environment` gives.
    public static func directory(
        _ base: Base, environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String? = nil
    ) -> String {
        if let configured = absolute(environment[base.variable]) { return configured }
        return ((home ?? Self.home(environment: environment)) as NSString).appendingPathComponent(base.defaultPath)
    }

    /// `$XDG_RUNTIME_DIR` when absolute; nil when the session has none — a
    /// bare ssh login, a container — and the caller decides what to do
    /// without one. The specification gives it no default.
    public static func runtimeDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        absolute(environment["XDG_RUNTIME_DIR"])
    }

    /// This user's home in the password database, when it has an absolute
    /// one. `getpwuid_r`, not `getpwuid`: this is called from any thread,
    /// and `getpwuid`'s answer lives in one static buffer.
    public static func passwordDatabaseHome() -> String? {
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var size = max(Int(sysconf(Int32(_SC_GETPW_R_SIZE_MAX))), 1024)
        while size <= 1 << 20 {
            // nil to try a larger buffer; .some(nil) for no entry.
            let found: String?? = withUnsafeTemporaryAllocation(of: CChar.self, capacity: size) { buffer in
                guard let base = buffer.baseAddress else { return .some(nil) }
                let status = getpwuid_r(getuid(), &entry, base, size, &result)
                if status == ERANGE { return .none }
                guard status == 0, result != nil, let directory = entry.pw_dir else { return .some(nil) }
                return .some(String(cString: directory))
            }
            guard let found else {
                size *= 2
                continue
            }
            return absolute(found)
        }
        return nil
    }

    /// The shell a terminal runs when it is given no command: the password
    /// database's, then `$SHELL`, then `/bin/sh`. One rule for the launch and
    /// for the tab title that names the shell before it names itself, so a
    /// `$SHELL` that disagrees with the database cannot name a shell that is
    /// not the one running. macOS falls back to `/bin/zsh`, its default
    /// shell; the only shell every Linux system is sure to have is `/bin/sh`.
    /// `passwordDatabase` stands in for the database in tests.
    public static func loginShell(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        passwordDatabase: () -> String? = passwordDatabaseShell
    ) -> String {
        if let shell = passwordDatabase(), !shell.isEmpty { return shell }
        if let shell = environment["SHELL"], !shell.isEmpty { return shell }
        return "/bin/sh"
    }

    /// This user's login shell in the password database, nil when it has no
    /// entry. `getpwuid_r`, as `passwordDatabaseHome` and for its reason.
    public static func passwordDatabaseShell() -> String? {
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var size = max(Int(sysconf(Int32(_SC_GETPW_R_SIZE_MAX))), 1024)
        while size <= 1 << 20 {
            // nil to try a larger buffer; .some(nil) for no entry.
            let found: String?? = withUnsafeTemporaryAllocation(of: CChar.self, capacity: size) { buffer in
                guard let base = buffer.baseAddress else { return .some(nil) }
                let status = getpwuid_r(getuid(), &entry, base, size, &result)
                if status == ERANGE { return .none }
                guard status == 0, result != nil, let shell = entry.pw_shell else { return .some(nil) }
                return .some(String(cString: shell))
            }
            guard let found else {
                size *= 2
                continue
            }
            return found
        }
        return nil
    }

    /// `path` when it names an existing directory, links followed, else
    /// `home`: where a terminal starts. The terminal bridge silently ignores
    /// a directory it cannot enter, and a session's record of where it
    /// started has to agree with where its shell did.
    public static func existingDirectory(_ path: String?, orHome home: String) -> String {
        var isDirectory: ObjCBool = false
        guard let path, FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return home }
        return path
    }

    /// `path` with a leading `~` resolved as a shell under the app's `HOME`
    /// would: `~`, `~/…` and the account the app runs as, by its own name
    /// (`~me`, `~me/…`), by `home`; any other `~name` by that account's
    /// entry in the password database, which only the database knows.
    /// Anything else — no leading `~`, an account the database does not
    /// know or one without an absolute home — comes back as it was.
    ///
    /// Not Foundation's tilde expansion: on Linux it reads the database for
    /// `~` too and ignores `$HOME`, so under a throwaway `HOME` a `~/notes`
    /// would name the real home's file. Nor `~me` by the database: that is
    /// the same real home under another spelling. One rule for every place
    /// a typed or printed path is expanded — a command-line project, a link
    /// in a terminal — so the two cannot disagree.
    ///
    /// `account` stands in for the database in tests: the named account's
    /// user ID and home, nil when there is no such account.
    public static func expandingTilde(
        _ path: String, home: String,
        account: (String) -> (uid: uid_t, home: String)? = passwordDatabaseAccount(named:)
    ) -> String {
        guard path.hasPrefix("~") else { return path }
        let afterTilde = path.dropFirst()
        let name = afterTilde.prefix { $0 != "/" }
        let rest = afterTilde.dropFirst(name.count)
        if name.isEmpty { return home + rest }
        guard let entry = account(String(name)) else { return path }
        if entry.uid == getuid() { return home + rest }
        return absolute(entry.home).map { $0 + rest } ?? path
    }

    /// The user ID and home of the account `name` in the password database,
    /// nil when it has none. `getpwnam_r`, not `getpwnam`: this is called
    /// from any thread, and `getpwnam`'s answer lives in one static buffer.
    public static func passwordDatabaseAccount(named name: String) -> (uid: uid_t, home: String)? {
        // A NUL would end the C string early and ask about another name.
        guard !name.isEmpty, !name.utf8.contains(0) else { return nil }
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var size = max(Int(sysconf(Int32(_SC_GETPW_R_SIZE_MAX))), 1024)
        while size <= 1 << 20 {
            // nil to try a larger buffer; .some(nil) for no entry.
            let found: (uid: uid_t, home: String)?? = withUnsafeTemporaryAllocation(
                of: CChar.self, capacity: size
            ) { buffer in
                guard let base = buffer.baseAddress else { return .some(nil) }
                let status = getpwnam_r(name, &entry, base, size, &result)
                if status == ERANGE { return .none }
                guard status == 0, result != nil else { return .some(nil) }
                return .some((entry.pw_uid, entry.pw_dir.map { String(cString: $0) } ?? ""))
            }
            guard let found else {
                size *= 2
                continue
            }
            return found
        }
        return nil
    }

    private static func absolute(_ value: String?) -> String? {
        guard let value, value.hasPrefix("/") else { return nil }
        return value
    }
}
#endif
