//
//  PaneClipboardText.swift
//  TerminalLinux
//

import TerminalResources

/// Every string the clipboard code shows a user, in one place.
///
/// Each string's raw value is its catalog key, looked up when it is shown
/// (`AppLocalization.string(forKey:)`). The keys are the exact English of
/// the macOS strings in `terminal/Localizable.xcstrings`, so those
/// translations carry over.
public enum PaneClipboardText: String, CaseIterable, Sendable {
    // The context menu, as `AlacrittyTerminalView.contextMenu` and
    // `SplitMenuTarget` build it. `paste` is also the paste prompt's button,
    // as on macOS.
    case copy = "Copy"
    case paste = "Paste"
    case selectAll = "Select All"
    /// The app's ⌘K command on macOS; offered in the pane's menu here.
    case clearTerminal = "Clear Terminal"
    case newBrowserTab = "New Browser Tab"
    case newBrowserPane = "New Browser Pane"
    case newFileTab = "New File Tab"
    case newFilePane = "New File Pane"
    case splitRight = "Split Right"
    case splitLeft = "Split Left"
    case splitUp = "Split Up"
    case splitDown = "Split Down"

    // The prompts `TerminalSession.terminalDidRequestClipboardConfirmation`
    // shows, for a paste and for a program's read.
    case unsafePasteTitle = "Warning: Potentially Unsafe Paste"
    case unsafePasteMessage =
        "Pasting this text to the terminal may be dangerous because it looks like one or more commands may execute."
    case cancel = "Cancel"
    case programReadTitle = "Authorize Clipboard Access"
    case programReadMessage =
        "A program is attempting to read from the clipboard. The current clipboard contents are shown below."
    case allow = "Allow"
    case deny = "Deny"
    /// Under a preview cut short at `PaneClipboardPolicy.previewLimit`; the
    /// count is the characters left out. Linux only: the macOS prompts do
    /// not say it yet, so the catalog has no translation for it.
    case previewOmitted = "%lld more characters are not shown. They are included too."

    /// The one way text leaves this module.
    @MainActor
    public var localized: String { AppLocalization.string(forKey: rawValue) }
}
