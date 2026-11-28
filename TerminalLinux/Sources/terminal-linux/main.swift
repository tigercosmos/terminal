//
//  main.swift
//  TerminalLinux
//

import Foundation
import TerminalApp
import TerminalResources
import WorkspaceModel

// Terminal on Linux: libadwaita windows, each with the projects sidebar, each
// project's tabs, and split panes of terminals; see `MainWindow`. Options are
// listed in `AppOptions`.
//
// This is only the entry point: the app itself is the `TerminalApp` library,
// which the end-to-end checks link too. They are a program of their own,
// `terminal-linux-check` (Sources/terminal-linux-check), never this one, so
// the installed app has no check in it and refuses a check's flags as it
// refuses any flag it does not know.

let options = AppOptions(CommandLine.arguments)

// Line by line even into a file or a pipe, so a log reads in the order
// things happened, interleaved correctly with stderr; and, in a debug
// build, a word when the bridge archive is not the one its sources make.
AppHost.prepareOutput()

// The language chosen in Settings, before any text is looked up: every
// lookup from here on answers in it (`AppSettings.savedLanguage`).
AppLocalization.useLanguage(AppSettings.savedLanguage(paths: AppPaths()).code)

// A flag it does not know, or one without the value it takes: said and
// refused before anything starts, rather than guessed at.
if let refusal = options.refusal {
    FileHandle.standardError.write(Data("terminal-linux: \(refusal)\n".utf8))
    exit(1)
}

if options.printResources {
    // Needs no display and starts nothing: where the files were found.
    exit(AppResources.printReport())
}

if options.printDesktopEntry {
    // Needs no display and starts nothing: the entry the Debian package
    // installs, on stdout.
    print(DesktopEntry.printed(
        executable: options.desktopEntryExecutable ?? DesktopEntry.currentExecutable(),
        icon: options.desktopEntryIcon ?? AppPaths.applicationID
    ), terminator: "")
    exit(0)
}

if options.installDesktopEntry || options.uninstallDesktopEntry {
    // Needs no display and starts nothing: a file written or removed.
    exit(DesktopEntry.run(install: options.installDesktopEntry, dryRun: options.dryRun, paths: AppPaths()))
}

AppHost.prepareToRun()
let app = TerminalApplication(options: options)
let status = app.run()
AppHost.finishRun()
// Settings' Relaunch Terminal, once everything of this run has ended: the
// windows, the terminals, the session bus name the new process will take.
if app.relaunchesOnExit { Relaunch.replaceProcess() }
exit(status == 0 ? 0 : 1)
