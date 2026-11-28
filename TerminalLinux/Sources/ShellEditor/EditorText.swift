//
//  EditorText.swift
//  TerminalLinux
//

import Foundation
import GtkInterop
import TerminalCore
import TerminalResources

/// Every string the editor shows a user, in one place.
///
/// Through `AppLocalization`, which answers from the app's String Catalogs.
/// The keys are the exact English of `terminal/Localizable.xcstrings` wherever
/// macOS shows the same text, so that catalog's translations carry over.
/// macOS's find bar is AppKit's own `NSTextFinder`, whose words are the
/// system's rather than the app's; the bar here needs its own, listed in
/// `newKeys`.
package enum EditorText {
    /// Keys the macOS catalog has no entry for yet. Each needs a Japanese and
    /// a Simplified Chinese translation when it is added.
    static let newKeys: Set<String> = [
        "Replace", "Replace All", "Match Case", "Whole Words", "Regular Expression", "Show Replace",
        "Keep My Changes", "This file changed on disk. You have unsaved changes.",
        "This file is read-only.", "Long lines: highlighting and wrapping are off for this file.",
    ]

    // MARK: Placeholders, worded as `FileTab` on macOS

    static var binaryFile: String { AppLocalization.string("Binary file") }

    // MARK: The bar above the editor, worded as `FileViewerView.saveErrorBar`

    static func couldNotSave(_ reason: String) -> String {
        AppLocalization.string("Could not save: \(reason)")
    }

    static var overwrite: String { AppLocalization.string("Overwrite") }
    static var reload: String { AppLocalization.string("Reload") }

    static var keepMine: String {
        AppLocalization.string("Keep My Changes", comment: "Bar button keeping unsaved edits over a change made on disk.")
    }

    static var changedOnDiskWhileDirty: String {
        AppLocalization.string(
            "This file changed on disk. You have unsaved changes.",
            comment: "Bar shown when a file with unsaved edits was changed by another program."
        )
    }

    static var readOnly: String {
        AppLocalization.string("This file is read-only.", comment: "Bar above a file the user cannot write.")
    }

    static var longLines: String {
        AppLocalization.string(
            "Long lines: highlighting and wrapping are off for this file.",
            comment: "Bar above a file whose very long lines would make highlighting too slow."
        )
    }

    // MARK: The unsaved-changes prompt, worded as `Project.confirmCloseUnsaved`

    /// The name as it really reads (`UntrustedText`): a newline or a
    /// bidirectional override in it could make the question name another
    /// file, and Don't Save act on the wrong one. Package-wide for the
    /// checks, which find the prompt by it.
    package static func saveChangesTitle(_ name: String) -> String {
        let shown = UntrustedText.singleLine(name)
        return AppLocalization.string(
            "Do you want to save the changes you made to \(shown)?",
            comment: "Unsaved file confirmation. The placeholder is a file name."
        )
    }

    static var saveChangesBody: String { AppLocalization.string("Your changes will be lost if you don't save them.") }
    static var save: String { AppLocalization.string("Save") }
    static var dontSave: String { AppLocalization.string("Don’t Save") }
    static var cancel: String { AppLocalization.string("Cancel") }

    // MARK: Find and replace

    static var find: String { AppLocalization.string("Find") }
    static var nextMatch: String { AppLocalization.string("Next match") }
    static var previousMatch: String { AppLocalization.string("Previous match") }

    static var closeFindBar: String {
        AppLocalization.string("Close find bar", comment: "Find bar button that closes it.")
    }

    static var replace: String {
        AppLocalization.string("Replace", comment: "Placeholder of the editor's replace field, and its button.")
    }

    static var replaceAll: String {
        AppLocalization.string("Replace All", comment: "Editor find bar button replacing every match.")
    }

    static var showReplace: String {
        AppLocalization.string("Show Replace", comment: "Editor find bar toggle showing the replace field.")
    }

    static var matchCase: String {
        AppLocalization.string("Match Case", comment: "Editor find bar option: matches must have the same case.")
    }

    static var wholeWords: String {
        AppLocalization.string("Whole Words", comment: "Editor find bar option: matches must be whole words.")
    }

    static var regularExpression: String {
        AppLocalization.string("Regular Expression", comment: "Editor find bar option: the query is a regular expression.")
    }

    // MARK: The context menu's pane splits, worded as the pane header's

    static var splitRight: String { AppLocalization.string("Split Right") }
    static var splitDown: String { AppLocalization.string("Split Down") }
}
