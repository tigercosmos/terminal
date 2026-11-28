//
//  NestedDisplay.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import CGtk
import Foundation

/// The X server a check runs on, proved to be one of the user's own private
/// servers before anything is opened on it, and the one rule every check
/// program shares for that.
///
/// A check opens windows, takes keyboard focus, replaces CLIPBOARD and
/// PRIMARY — which on X11 belong to the whole display — and sends real input
/// through XTest, which no program can tell from a person's. Run against the
/// desktop's display it would overwrite what the user copied and type into
/// whatever is open there. So a display is used only when every condition
/// holds:
///
/// - the name is a local display spelled `:N` or `:N.S` — no host, no
///   `unix:` prefix, nothing that could reach another machine or be another
///   spelling of the desktop (`localhost:0`, `unix:0`);
/// - `N` is not 0, which is the user's desktop on this machine, whatever
///   else is true;
/// - the name is exactly the one the check was pointed at on its command
///   line, which has no default, and `DISPLAY` says the same, so a stray
///   `DISPLAY` cannot choose the target;
/// - the server holding `/tmp/.XN-lock` is a running `Xvfb` or `Xephyr`,
///   started for display `:N` and owned by this user — the two servers that
///   are never a desktop. `Xvfb` has no window at all, so a run on it puts
///   nothing on the user's screen; `Xephyr` shows what the check sees;
/// - once GTK is up, the display it opened has that very name.
package enum NestedDisplay {
    /// Throws unless `name` is a private display of this user's that the
    /// check was pointed at as `expected` (the conditions above, all but
    /// GTK's).
    package static func validate(_ name: String, expected: String) throws {
        guard let number = localDisplayNumber(name) else {
            throw CheckFailure("refusing display '\(name)': only a local display spelled :N is accepted")
        }
        guard number != 0 else {
            throw CheckFailure("refusing display '\(name)': display 0 is the desktop")
        }
        guard name == expected else {
            throw CheckFailure("refusing display '\(name)': the check was pointed at '\(expected)'")
        }
        let environment = ProcessInfo.processInfo.environment["DISPLAY"] ?? ""
        guard environment == name else {
            throw CheckFailure("refusing display '\(name)': DISPLAY is '\(environment)'; they must agree")
        }
        let lockPath = "/tmp/.X\(number)-lock"
        guard let lock = try? String(contentsOfFile: lockPath, encoding: .utf8),
              let pid = Int32(lock.trimmingCharacters(in: .whitespacesAndNewlines))
        else { throw CheckFailure("refusing display '\(name)': no server lock at \(lockPath)") }
        let command = (try? String(contentsOfFile: "/proc/\(pid)/comm", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let command, ["Xephyr", "Xvfb"].contains(command) else {
            throw CheckFailure(
                "refusing display '\(name)': its server (pid \(pid)) is \(command ?? "gone"), not Xephyr or Xvfb"
            )
        }
        var owner = stat()
        guard stat("/proc/\(pid)", &owner) == 0, owner.st_uid == getuid() else {
            throw CheckFailure("refusing display '\(name)': \(command) pid \(pid) is not this user's")
        }
        let arguments = (try? Data(contentsOf: URL(fileURLWithPath: "/proc/\(pid)/cmdline")))
            .map { $0.split(separator: 0).map { String(decoding: $0, as: UTF8.self) } } ?? []
        guard arguments.contains(":\(number)") else {
            throw CheckFailure("refusing display '\(name)': \(command) pid \(pid) was not started for :\(number)")
        }
    }

    /// Why `name` may not be used once GTK is up, or nil when it may: every
    /// condition, GTK's included.
    package static func refusal(for name: String) -> String? {
        do {
            try validate(name, expected: name)
        } catch {
            return "\(error)"
        }
        let opened = openedName()
        guard opened == name else { return "refusing display '\(name)': GTK opened '\(opened ?? "none")'" }
        return nil
    }

    /// The command-line form, for a check that has not started GTK yet:
    /// `name` (the value of `flag`, nil when the flag is missing) must pass
    /// `validate`, or the check exits with status 2 saying why. Then GDK is
    /// held to that server (`prepareEnvironment`). Returns the name.
    package static func enforce(_ name: String?, flag: String, program: String) -> String {
        guard let name else {
            refuse(
                "needs \(flag) :N naming an Xvfb or Xephyr of this user's (Xvfb :N -screen 0 1800x1200x24 -nolisten tcp &)",
                program: program
            )
        }
        do {
            try validate(name, expected: name)
        } catch {
            exit(with: "\(program): \(error)")
        }
        prepareEnvironment()
        return name
    }

    /// After GTK has opened its display: the one it opened must be `name`,
    /// or the check exits with status 2 before anything is shown.
    package static func verifyOpened(_ name: String, program: String) {
        let opened = openedName()
        guard opened == name else { refuse("GTK opened '\(opened ?? "none")', not \(name)", program: program) }
    }

    /// Exits with status 2, saying why `program` will not run.
    package static func refuse(_ reason: String, program: String) -> Never {
        exit(with: "\(program): refusing to run: \(reason)")
    }

    /// GDK held to X11 — a `WAYLAND_DISPLAY` would otherwise win and reach
    /// the desktop's compositor — and GTK's own input method rather than
    /// the desktop's (fcitx5 or IBus), whose module talks to the session's
    /// daemon over D-Bus and would send it the check's keys. Call before GTK
    /// initializes.
    package static func prepareEnvironment() {
        setenv("GDK_BACKEND", "x11", 1)
        unsetenv("WAYLAND_DISPLAY")
        setenv("GTK_IM_MODULE", "gtk-im-context-simple", 1)
    }

    /// `N` of `:N` or `:N.S`; nil for anything else.
    package static func localDisplayNumber(_ name: String) -> Int? {
        guard name.hasPrefix(":") else { return nil }
        let parts = name.dropFirst().split(separator: ".", omittingEmptySubsequences: false)
        let isDigits = { (part: Substring) in !part.isEmpty && part.allSatisfy { ("0"..."9").contains($0) } }
        guard (1...2).contains(parts.count), parts.allSatisfy(isDigits) else { return nil }
        return Int(parts[0])
    }

    private static func openedName() -> String? {
        gdk_display_get_default().flatMap { gdk_display_get_name($0) }.map { String(cString: $0) }
    }

    private static func exit(with line: String) -> Never {
        FileHandle.standardError.write(Data("\(line)\n".utf8))
        Foundation.exit(2)
    }
}
