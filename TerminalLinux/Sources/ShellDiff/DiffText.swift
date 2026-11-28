//
//  DiffText.swift
//  TerminalLinux
//

import Foundation
import GtkInterop
import TerminalCore
import TerminalResources
import WorkspaceModel

/// Every string the diff view shows, in one place.
///
/// Through `AppLocalization`, which answers from the app's String Catalogs:
/// the macOS one, then the Linux one. Each key is the macOS app's English
/// text exactly as `terminal/CompareDiffView.swift` writes it, so the
/// translations the catalog has carry over. The keys macOS does not have are
/// marked where they are defined.
enum DiffText {
    /// The left column's header tooltip.
    static func targetHelp(_ compare: CompareTab) -> String {
        let name = UntrustedText.singleLine(compare.targetName)
        let short = compare.shortOID
        return short.isEmpty
            ? AppLocalization.string("The file as of \(name) — read-only")
            : AppLocalization.string("The file as of \(name) (\(short)) — read-only")
    }

    /// The right column's header tooltip.
    static func workingHelp(_ compare: CompareTab) -> String {
        switch compare.sides {
        case .staged:
            return AppLocalization.string("The file as staged in the index — read-only")
        case .commit(_, _, let shortHash):
            return AppLocalization.string("The file as of commit \(shortHash) — read-only")
        case .revision, .unstaged, .untracked:
            if let host = compare.remoteHost {
                return AppLocalization.string(
                    "The working tree on \(host) — read-only",
                    comment: "Compare header for a working tree on a remote host. The placeholder is a hostname."
                )
            }
            // Not in the macOS catalog: macOS names ⌘S here.
            return AppLocalization.string(
                "Your working tree — edit here and press Ctrl+S to save",
                comment: "Compare header tooltip for the editable column."
            )
        }
    }

    /// Not in the macOS catalog (the macOS view uses it untranslated).
    static var unsavedChanges: String {
        AppLocalization.string("Unsaved changes", comment: "Accessibility label of the dot marking unsaved edits.")
    }

    static func couldNotSave(_ message: String) -> String {
        AppLocalization.string("Could not save: \(message)")
    }

    static var overwrite: String { AppLocalization.string("Overwrite") }
    static var reload: String { AppLocalization.string("Reload") }

    /// The editor's key and words (`EditorText.keepMine`), already in the
    /// Linux catalog.
    static var keepMine: String {
        AppLocalization.string("Keep My Changes", comment: "Bar button keeping unsaved edits over a change made on disk.")
    }

    static var changedOnDisk: String {
        AppLocalization.string("This file changed on disk since you opened it.")
    }

    /// Not in the macOS catalog (the macOS view uses it untranslated).
    static var unaligned: String {
        AppLocalization.string(
            "This file is too large to line up side by side. Both versions are shown in full, but matching lines are not levelled."
        )
    }

    /// Not in the macOS catalog (the macOS view uses it untranslated).
    static func notInTarget(_ name: String) -> String {
        AppLocalization.string(
            "Not in \(name)",
            comment: "Shown over the target column when the file does not exist there."
        )
    }

    /// Not in the macOS catalog (the macOS view uses it untranslated).
    static var deletedFromWorkingTree: String { AppLocalization.string("Deleted from your working tree") }

    static var loading: String { AppLocalization.string("Loading…") }

    /// New on Linux: macOS has no change navigation.
    static var previousChange: String {
        AppLocalization.string("Previous Change", comment: "Button that scrolls a comparison to the change above.")
    }

    /// New on Linux: macOS has no change navigation.
    static var nextChange: String {
        AppLocalization.string("Next Change", comment: "Button that scrolls a comparison to the change below.")
    }
}
