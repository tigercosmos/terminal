//
//  AppHost.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GLibMainQueue
import TerminalCore
import TerminalPane
import TerminalResources

/// What a process running the app does around it, in this order: both the
/// app (`terminal-linux`) and its end-to-end checks (`terminal-linux-check`)
/// run the same host, and differ only in what they make between
/// `prepareToRun` and `finishRun`.
///
/// The rest of the host's construction is the types themselves:
/// `TerminalApplication` is the app as the desktop sees it — unique, under
/// `AppPaths.applicationID`, with the desktop's effects; a check makes an
/// `AppShell` of its own instead, in an application that is not unique, over
/// `AppPaths` and `AppEffects` of its own.
package enum AppHost {
    /// First of all.
    package static func prepareOutput() {
        // Line by line even into a file or a pipe, so a log of a run reads in
        // the order things happened, interleaved correctly with stderr.
        setvbuf(stdout, nil, _IOLBF, 0)

        #if DEBUG
        // `swift build` alone links whatever Rust bridge archive is there; a
        // build from a checkout says when that is not the bridge its sources
        // make.
        if let finding = BridgeArchiveFreshness.runningFinding() {
            FileHandle.standardError.write(Data((BridgeArchiveFreshness.message(finding) + "\n").utf8))
        }
        #endif
    }

    /// What has to be in place before an application is made and run.
    package static func prepareToRun() {
        // A program that closes its end of a pipe the app writes to must cost
        // a write error, not the whole process — without every program the
        // app starts inheriting the ignored SIGPIPE.
        ChildProcessSignals.ignoreInThisProcessOnly(SIGPIPE)
        // Before GTK starts: a font map snapshots fontconfig's list on first
        // use, and GTK's own (which draws the composition overlay, the font
        // chooser and the settings preview) must see the bundled faces.
        AppResources.registerBundledFonts()
        // Without this neither `DispatchQueue.main` nor the main actor ever
        // runs under `g_application_run`, and no bridge event would arrive.
        GLibMainQueue.install()
        // GtkSourceView's types and style managers, once, before the editor
        // or the diff view makes a view; both also guard against a missing
        // call.
        gtk_source_init()
    }

    /// Once `g_application_run` has returned.
    package static func finishRun() {
        // The last window's shells may still be owed their SIGKILL.
        TerminalPane.finishClosing()
    }
}
