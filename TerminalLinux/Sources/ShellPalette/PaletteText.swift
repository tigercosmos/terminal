//
//  PaletteText.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TerminalResources
import WorkspaceModel

/// Every string the palette shows, in one place.
///
/// Through `AppLocalization`, which answers from the app's String Catalogs:
/// the macOS one, then the Linux one. Each key is the macOS palette's
/// English text exactly as `terminal/Localizable.xcstrings` keys it, so its
/// translations carry over; the one key macOS does not have is marked.
enum PaletteText {
    static var commands: String {
        AppLocalization.string("Commands", comment: "Command palette section title.")
    }

    static var files: String {
        AppLocalization.string("Files", comment: "Command palette section title.")
    }

    static var sessions: String {
        AppLocalization.string("Sessions", comment: "Command palette section title.")
    }

    static var searchPlaceholder: String {
        AppLocalization.string(
            "Search commands, files, and sessions…",
            comment: "Placeholder of the command palette's search field."
        )
    }

    static var noMatches: String {
        AppLocalization.string("No matches", comment: "Shown in the command palette when nothing matches the query.")
    }

    static func closeProject(_ name: String) -> String {
        AppLocalization.string(
            "Close Project: \(name)",
            comment: "Command palette entry that closes the selected project. The placeholder is its name."
        )
    }

    static func switchToProject(_ name: String) -> String {
        AppLocalization.string(
            "Switch to Project: \(name)",
            comment: "Command palette entry that selects another project. The placeholder is its name."
        )
    }

    /// New on Linux: the palette window's and result list's accessible name.
    /// macOS has only the menu item "Command Palette…", whose ellipsis a
    /// screen reader would read out.
    static var commandPalette: String {
        AppLocalization.string("Command Palette", comment: "Accessible name of the command palette and its result list.")
    }

    /// The FPS counter's entry while the badge shows; the command's own
    /// title is "Show FPS Counter".
    static var hideFPSCounter: String {
        AppLocalization.string("Hide FPS Counter", comment: "Command palette entry that hides the FPS badge.")
    }

    /// New on Linux: a file chosen in the palette that is no longer a file
    /// inside the project — replaced by a link out of it, or gone.
    static func notOpened(_ path: String) -> String {
        AppLocalization.string(
            "“\(path)” is no longer a file inside the project, so it was not opened.",
            comment: "Toast when a file chosen in the command palette has been moved, removed or replaced by a link leading out of the project since it was listed. The placeholder is its path in the project."
        )
    }

    /// A command's title in the user's language, under its macOS key, with
    /// its number in a key such as "Tab %lld".
    static func title(of command: Command) -> String {
        AppLocalization.string(
            forKey: command.titleKey, arguments: command.titleArgument.map { [.integer(Int64($0))] } ?? []
        )
    }
}
