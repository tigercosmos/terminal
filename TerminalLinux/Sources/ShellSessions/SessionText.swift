//
//  SessionText.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TerminalResources

/// Every string the sessions piece shows a user, in one place.
///
/// Through `AppLocalization`, which answers from the app's String Catalogs.
/// The keys are the exact English of the macOS strings in
/// `terminal/Localizable.xcstrings` wherever macOS shows the same text, so
/// that catalog's translations carry over unchanged. `newKeys` lists the
/// ones macOS does not have.
enum SessionText {
    /// Keys the macOS catalog has no entry for yet. Each needs a Japanese and
    /// a Simplified Chinese translation when it is added.
    static let newKeys: Set<String> = ["The shell could not start"]

    static var appName: String {
        AppLocalization.string("Terminal", comment: "The app's name, as a window title.")
    }

    static var shellFailedTitle: String {
        AppLocalization.string(
            "The shell could not start",
            comment: "Title shown in place of a terminal whose shell failed to launch."
        )
    }

    /// The divider between replayed scrollback and the new shell, in the
    /// app's language: the macOS `TerminalHistorySerializer.restoredBannerLabel`.
    static var restoredBannerLabel: String {
        AppLocalization.string(
            "Session Contents Restored",
            comment: "Divider between restored terminal scrollback and a new live shell."
        )
    }

    // MARK: Find bar, worded as `TerminalFindBar` on macOS

    static var findPlaceholder: String {
        AppLocalization.string("Find", comment: "Placeholder of the terminal find bar's field.")
    }

    static var nextMatch: String {
        AppLocalization.string("Next match", comment: "Find bar button that moves to the next match.")
    }

    static var previousMatch: String {
        AppLocalization.string("Previous match", comment: "Find bar button that moves to the previous match.")
    }

    static var closeFindBar: String {
        AppLocalization.string("Close find bar", comment: "Find bar button that closes it.")
    }

    // MARK: Alerts, worded as `TerminalSession` and `TerminalNotificationService`

    static var bellNotification: String {
        AppLocalization.string("Terminal bell", comment: "Notification body when an unfocused terminal rings its bell.")
    }

    // MARK: The prompt before a link that may launch an application

    static var unsafeLinkTitle: String {
        AppLocalization.string(
            "Warning: Potentially Unsafe Link",
            comment: "Title of the prompt shown before opening a terminal link outside the browser."
        )
    }

    static var unsafeLinkMessage: String {
        AppLocalization.string(
            "This link opens outside your browser, so it may launch an application. The link text in the terminal can differ from where it actually leads; the real destination is shown below.",
            comment: "Explanation in the prompt shown before opening a terminal link outside the browser."
        )
    }

    static var openLink: String {
        AppLocalization.string("Open Link", comment: "Button that opens the link the prompt is about.")
    }

    static var cancel: String {
        AppLocalization.string("Cancel", comment: "Button that dismisses a prompt without acting.")
    }
}
