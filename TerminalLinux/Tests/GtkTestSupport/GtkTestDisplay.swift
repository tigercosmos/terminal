//
//  GtkTestDisplay.swift
//  TerminalLinux
//

import CGtk
import Foundation

/// GTK opened on the display the test process was given, once a process:
/// what each test target's `TestDisplay` builds on, after whatever isolation
/// of its own it sets up first (its home and XDG directories, git's
/// configuration) and before the log watch it wants (`LogWatch`).
///
/// CI has no display, so every suite that makes a widget is enabled only on
/// its target's `TestDisplay.isAvailable` and is reported as skipped, not
/// failed, without one. Locally, run under an isolated Xvfb, never the
/// desktop's display:
/// `DISPLAY=:73 GDK_BACKEND=x11 GTK_A11Y=none swift test --filter GtkInteropTests`,
/// or `make test-linux-display`, which starts one.
///
/// No test presents a window: widgets are made, measured and allocated, and
/// dialogs are answered with `gtk_dialog_response`, all without mapping
/// anything.
public enum GtkTestDisplay {
    /// Whether `gtk_init_check` found a display, asked once, on the main
    /// actor, where every test touching GTK runs. Under swift-testing on Linux
    /// the main actor is libdispatch's main queue serviced by a pool thread
    /// (the harness parks the process's first thread in `dispatchMain`), so
    /// GTK here is used from one serial queue rather than one thread. GTK has
    /// no thread-identity checks and GLib's default context is acquired per
    /// iteration, so serial use is what matters; the app itself runs GTK on
    /// its first thread.
    // A display too: GTK 4.6 answers a second check as initialized after a
    // first one failed, as in a run of every target in one process.
    //
    // Drawn with Cairo, unless the run names a renderer. A GL context is
    // current on one thread, and that is the one thread identity this serial
    // use does not get around: a window a test presented was drawn by GSK's
    // GL renderer on one pool thread, the queue moved to another across an
    // `await`, `gdk_gl_context_make_current` failed there, and GSK aborted
    // the whole test process on its incomplete framebuffer — now and then,
    // on CI. Nothing here tests GSK's choice of renderer; the pane's own GL
    // is checked by programs that run GTK on their first thread.
    private static let gtkIsOpen: Bool = {
        setenv("GSK_RENDERER", "cairo", 0)
        return gtk_init_check() != 0 && gdk_display_get_default() != nil
    }()

    /// libadwaita's own initialization, which `AdwApplication` would do in
    /// the app and its style manager needs; once, after GTK's.
    private static let adwaitaIsInitialized: Bool = {
        adw_init()
        return true
    }()

    /// GTK on a display — and, with `adwaita`, libadwaita initialized after
    /// it — or false when there is no display to open.
    public static func open(adwaita: Bool) -> Bool {
        guard gtkIsOpen else { return false }
        if adwaita { _ = adwaitaIsInitialized }
        return true
    }

    /// Whether `DISPLAY` names one of this user's own private X servers
    /// (`privateDisplayRefusal`): for a target whose tests must not open
    /// anything on a desktop even when run outside the display script, and
    /// for every opt-in picture and input suite.
    public nonisolated static var namesPrivateDisplay: Bool {
        guard let display = ProcessInfo.processInfo.environment["DISPLAY"] else { return false }
        return privateDisplayRefusal(display) == nil
    }

    /// Why `name` is not one of this user's private X servers, or nil when
    /// it is. A test that opens windows, takes the keyboard or sends XTest
    /// input — which no program can tell from a person's — must never reach
    /// a desktop, so every condition must hold:
    ///
    /// - the name is a local display spelled `:N` or `:N.S`: no host, no
    ///   `unix:`, nothing that is another spelling of the desktop;
    /// - `N` is not 0 — and `:00` or `:00.1` is display 0 too, as Xlib reads
    ///   the number;
    /// - the server holding `<lockDirectory>/.XN-lock` is a running `Xvfb` or
    ///   `Xephyr`, owned by this user and started for `:N` — the two servers
    ///   that are never a desktop, so a desktop session on `:1` is refused
    ///   too.
    ///
    /// The same rule as the check programs' `NestedDisplay.validate`
    /// (`Sources/CheckSupport`), copied rather than imported: test support
    /// does not build on a check program's library. `lockDirectory` and
    /// `processRoot` are `/tmp` and `/proc` but for this rule's own tests.
    public nonisolated static func privateDisplayRefusal(
        _ name: String, lockDirectory: String = "/tmp", processRoot: String = "/proc"
    ) -> String? {
        guard let number = localDisplayNumber(name) else {
            return "'\(name)' is not a local display spelled :N"
        }
        guard number != 0 else { return "'\(name)' is display 0, the desktop" }
        let lockPath = "\(lockDirectory)/.X\(number)-lock"
        guard let lock = try? String(contentsOfFile: lockPath, encoding: .utf8),
              let pid = Int32(lock.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return "no server lock at \(lockPath)" }
        let command = (try? String(contentsOfFile: "\(processRoot)/\(pid)/comm", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let command, ["Xephyr", "Xvfb"].contains(command) else {
            return "the server of '\(name)' (pid \(pid)) is \(command ?? "gone"), not Xvfb or Xephyr"
        }
        var owner = stat()
        guard stat("\(processRoot)/\(pid)", &owner) == 0, owner.st_uid == getuid() else {
            return "\(command) pid \(pid) is not this user's"
        }
        let arguments = (try? Data(contentsOf: URL(fileURLWithPath: "\(processRoot)/\(pid)/cmdline")))
            .map { $0.split(separator: 0).map { String(decoding: $0, as: UTF8.self) } } ?? []
        guard arguments.contains(":\(number)") else { return "\(command) pid \(pid) was not started for :\(number)" }
        return nil
    }

    /// `N` of `:N` or `:N.S`; nil for anything else.
    public nonisolated static func localDisplayNumber(_ name: String) -> Int? {
        guard name.hasPrefix(":") else { return nil }
        let parts = name.dropFirst().split(separator: ".", omittingEmptySubsequences: false)
        let isDigits = { (part: Substring) in !part.isEmpty && part.allSatisfy { ("0"..."9").contains($0) } }
        guard (1...2).contains(parts.count), parts.allSatisfy(isDigits) else { return nil }
        return Int(parts[0])
    }

    /// Where an opt-in picture or timing test writes — a directory, or for
    /// a timing test the file it appends to: what the environment variable
    /// `variable` names, when it names one and the display is a private one
    /// (`namesPrivateDisplay`); otherwise nil, and the test does not run.
    public nonisolated static func shotsDirectory(from variable: String) -> String? {
        guard let directory = ProcessInfo.processInfo.environment[variable], !directory.isEmpty,
              namesPrivateDisplay
        else { return nil }
        return directory
    }
}
