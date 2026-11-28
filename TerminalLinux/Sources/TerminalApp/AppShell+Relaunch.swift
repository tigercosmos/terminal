//
//  AppShell+Relaunch.swift
//  TerminalLinux
//
//  `relaunch()` of terminal/SettingsView.swift at c8401e4.
//

import Foundation
import ProcessReplacement
import ShellSettings
import TerminalCore

extension AppShell {
    /// Hands Settings its Relaunch Terminal button.
    func installRelaunch() {
        SettingsWindow.relaunch = { [weak self] in self?.relaunch() }
    }

    /// Settings' Relaunch Terminal, which a new language needs: the
    /// ordinary quit, once for every window — each unsaved file and diff of
    /// each window asked about, every window's session
    /// and the scrollback saved, every terminal ended as at any quit — and
    /// then a new process in this one's place (`Relaunch.replaceProcess`,
    /// once the main loop has ended), which restores the session as any
    /// launch does. The terminals do not survive it: their shells end with
    /// the old process and restored ones start afresh, replaying their
    /// scrollback if Settings says to.
    ///
    /// macOS starts the new instance first and quits once it is up, so a
    /// failure leaves the app running. Here the app is unique on the
    /// session bus, and a new process started before this one has gone
    /// would hand itself to this one and exit — so the old one goes first,
    /// and the program to run is opened before anything ends
    /// (`Relaunch.prepare`): removed or replaced at its path while the
    /// prompts are up, it still runs. Nil once the quit has begun, the
    /// reason otherwise. Cancelling a prompt cancels the relaunch with the
    /// quit.
    func relaunch() -> String? {
        if let problem = Relaunch.prepare() { return problem }
        quit(.user, relaunching: true)
        return nil
    }
}

/// How the app replaces its process after a relaunch's quit.
package enum Relaunch {
    /// The program to start again: this one, as `/proc/self/exe` names it.
    /// A program rebuilt or reinstalled since it started is named "(deleted)"
    /// there — its new copy at the same path is the one to run, as macOS
    /// opens whatever is at its bundle's path.
    package static func executable() -> String {
        let link = (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")) ?? CommandLine.arguments[0]
        let deleted = " (deleted)"
        return link.hasSuffix(deleted) ? String(link.dropLast(deleted.count)) : link
    }

    /// The program `prepare` opened, held until the process is replaced: a
    /// cancelled relaunch keeps it until the next one opens it again. Its
    /// descriptor is close-on-exec, so nothing the app starts meanwhile
    /// inherits it.
    package private(set) static var program: ProcessReplacement.Program?

    /// Why the program could not be started again — gone, not executable,
    /// or not a program at all — or nil when it can. Opens nothing it keeps.
    package static func problem() -> String? {
        switch ProcessReplacement.Program.open(executable()) {
        case .success(let opened):
            opened.close()
            return nil
        case .failure(let error):
            return error.description
        }
    }

    /// Opens the program a relaunch will run, before its quit begins, or
    /// says why it cannot be run.
    static func prepare() -> String? {
        switch ProcessReplacement.Program.open(executable()) {
        case .success(let opened):
            program?.close()
            program = opened
            return nil
        case .failure(let error):
            return error.description
        }
    }

    /// Replaces this process with a new run of the program `prepare` opened
    /// (opened now if it was not), with no arguments: the directories this
    /// run was started with are in the saved session already, and a check's
    /// flags are not a relaunch's. The environment and the working directory
    /// carry over, as they would from the desktop; no descriptor but the
    /// standard three does. Should that fail, says why on stderr and starts
    /// this run's own program again, from `/proc/self/exe` — the user gets
    /// the app back, if not the version at the path. Returns only if
    /// nothing could start, having said so.
    package static func replaceProcess() {
        let say = { (message: String) in
            FileHandle.standardError.write(Data("terminal-linux: relaunch: \(message)\n".utf8))
        }
        if program == nil, let problem = prepare() { say("\(problem); starting \(ProcessReplacement.selfExecutable) instead") }
        let arguments = [CommandLine.arguments.first ?? executable()]
        if let program { return ProcessReplacement.replace(with: program, arguments: arguments, report: say) }
        switch ProcessReplacement.Program.open(ProcessReplacement.selfExecutable) {
        case .success(let opened): ProcessReplacement.replace(with: opened, arguments: arguments, fallback: nil, report: say)
        case .failure(let error): say("could not start \(error)")
        }
    }
}
