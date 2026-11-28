//
//  AppOptions.swift
//  TerminalLinux
//

import Foundation

/// What the command line asked for.
///
///     terminal-linux [directory…] [--quit-after seconds]
///     terminal-linux --install-desktop-entry [--dry-run] | --uninstall-desktop-entry
///     terminal-linux --print-desktop-entry [--exec path] [--icon name]
///     terminal-linux --print-resources
///     terminal-linux --gapplication-service
///
/// Every flag but one is the app's own; what is left are the directories to
/// open, which GApplication is shown with that one flag, so its own option
/// parsing never sees a flag it does not know. Any other flag — a check's
/// (`terminal-linux-check` has those), a typo — is `unknownFlags`, which the
/// app refuses rather than taking for a directory.
///
/// The one is GApplication's `--gapplication-service`, the only option of
/// the toolkit's a session passes: a D-Bus service file for the app's name
/// starts it so, and the service then waits for the bus's `Activate` or
/// `Open` instead of opening a window itself. GTK 4 takes no options of its
/// own — the display comes from `DISPLAY` or `WAYLAND_DISPLAY`, the class
/// from the application ID — so GTK 3's `--display`, `--class`, `--name` and
/// `--g-fatal-warnings` are unknown here as they would be to GApplication,
/// and refused before it would stop on them with less to say.
package struct AppOptions {
    package var installDesktopEntry = false
    package var uninstallDesktopEntry = false
    /// With `--install-desktop-entry`: check that nothing is in the way of
    /// the entry and its icons, and write nothing — what `make install`
    /// asks before it writes anything. A flag of that one only: alone, it is
    /// unknown.
    package var dryRun = false
    /// Print the desktop entry, and exit (`DesktopEntry.printed`): what the
    /// Debian package installs, written by no one but the package manager.
    package var printDesktopEntry = false
    /// With `--print-desktop-entry`: the program `Exec` names, and the icon
    /// `Icon` names. Flags of that one only: alone, each is unknown.
    package var desktopEntryExecutable: String?
    package var desktopEntryIcon: String?
    /// Print where the app's files were found, and exit
    /// (`AppResources.printReport`).
    package var printResources = false
    /// Quit, as a signal would, this many seconds after the window opens.
    package var quitAfter: Double?
    /// The arguments that are not flags: directories to open as projects.
    package var directories: [String] = []
    /// Arguments before `--` that look like flags and are none of the above.
    package var unknownFlags: [String] = []
    /// Flags whose value is missing or not one they take, such as a
    /// `--quit-after` with no number, a negative one, or another flag where
    /// its number should be. Refused like an unknown flag.
    package var invalidValues: [String] = []
    /// The toolkit's options given, for GApplication to act on.
    package var toolkitFlags: [String] = []

    /// The longest `--quit-after`: a day. Past it the milliseconds the
    /// timer takes would overflow, and no check runs that long.
    package static let quitAfterRange: ClosedRange<Double> = 0...86_400

    /// Flags followed by a value, which is therefore not a directory.
    private static let valueFlags: Set<String> = ["--quit-after", "--exec", "--icon"]

    /// GApplication's options a session may pass, which go to it unchanged.
    static let toolkitOptions: Set<String> = ["--gapplication-service"]

    package init(_ arguments: [String]) {
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if Self.valueFlags.contains(argument) {
                let value = Self.value(at: index, in: arguments)
                if value != nil { index += 1 }
                switch argument {
                case "--quit-after":
                    quitAfter = value.flatMap(Self.seconds)
                    if quitAfter == nil { invalidValues.append(argument) }
                case "--exec", "--icon":
                    // An empty value would name no program, or no icon.
                    guard let value, !value.isEmpty else { invalidValues.append(argument); break }
                    if argument == "--exec" { desktopEntryExecutable = value } else { desktopEntryIcon = value }
                default: break
                }
                continue
            }
            switch argument {
            case "--install-desktop-entry": installDesktopEntry = true
            case "--uninstall-desktop-entry": uninstallDesktopEntry = true
            case "--print-desktop-entry": printDesktopEntry = true
            case "--dry-run": dryRun = true
            case "--print-resources": printResources = true
            case _ where Self.toolkitOptions.contains(argument): toolkitFlags.append(argument)
            // `--` ends the flags, so a directory named like one can still
            // be opened.
            case "--": directories += arguments[index...]; index = arguments.count
            case _ where argument.hasPrefix("-") && argument != "-": unknownFlags.append(argument)
            default: directories.append(argument)
            }
        }
        if dryRun, !installDesktopEntry || uninstallDesktopEntry { unknownFlags.append("--dry-run") }
        if !printDesktopEntry {
            if desktopEntryExecutable != nil { unknownFlags.append("--exec") }
            if desktopEntryIcon != nil { unknownFlags.append("--icon") }
        }
    }

    /// The value a flag before `index` takes: the argument there, unless it
    /// is missing or is itself a flag. A flag is never a value — in
    /// `--quit-after --print-resources` the number is missing, and the flag
    /// after it still counts — so a value cannot begin with a dash. The
    /// check's options (`terminal-linux-check`) read theirs the same way.
    package static func value(at index: Int, in arguments: [String]) -> String? {
        guard arguments.indices.contains(index), !arguments[index].hasPrefix("-") else { return nil }
        return arguments[index]
    }

    /// `text` as a number of seconds the app can wait: finite and within
    /// `quitAfterRange`. NaN and infinity parse as doubles, and the timer's
    /// conversion to whole milliseconds would trap on them.
    package static func seconds(_ text: String) -> Double? {
        guard let value = Double(text), value.isFinite, quitAfterRange.contains(value) else { return nil }
        return value
    }

    /// The first flag the app refuses — with no value it takes, else
    /// unknown — as the line to print, or nil when there is none. The value
    /// first: in `--quit-after -1` the `-1` is unknown only because it is
    /// no number of seconds.
    package var refusal: String? {
        if let flag = invalidValues.first {
            guard flag == "--quit-after" else { return AppText.needsValue(flag) }
            return AppText.needsSeconds(flag, maximum: Int(Self.quitAfterRange.upperBound))
        }
        return unknownFlags.first.map(AppText.unknownOption)
    }
}
