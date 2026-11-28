//
//  ShownTitle.swift
//  TerminalLinux
//

import Foundation
import TerminalCore

/// A title or a name as a label shows it: the one rule for the tab strip,
/// the sidebar, the switcher, a pane's header, the window title, the menus,
/// the palette, the Agents section and a desktop notification.
///
/// A program in a pane picks its terminal's title (OSC 0 and 2) and the text
/// of its notifications (OSC 9 and 777), and a file's name is whatever a
/// repository or an archive called it. Shown as they are, a bidirectional
/// override reorders the rest of the label — `ab\u{202E}cd` reads `abdc`,
/// enough to make one tab pass for another — an invisible character hides
/// between two letters, and a title of megabytes, which nothing stops a
/// program sending, is laid out whole by every label that shows it.
///
/// Display only. The model keeps the real string — `TerminalSession.title`,
/// `PaneTab.displayTitle`, `Project.name` — and so does automation
/// (`pane.list`, `debug.state`, `+pane current`), as macOS's does: a script
/// reading a title back gets what the program set, and a rename field is
/// filled with the name it edits. Each sink calls this, never the model on
/// its way in.
///
/// Two forms, both cut to `maximumScalars` after only `maximumBytes` bytes
/// are read:
/// - ``prose(_:)``: text a person or a program wrote — a terminal's or a
///   page's title, the name the user gave a tab or project, an agent's name,
///   a notification. `UntrustedText.singleLineProse`: its emoji and its
///   scripts keep their joiners and variation selectors, and every other
///   invisible character, the bidirectional formatting characters first,
///   is shown as U+FFFD.
/// - ``name(_:)``: a file's name, which an operation acts on, so nothing
///   invisible in it is drawn as itself: `UntrustedText.singleLine`.
///
/// Neither escapes markup; a sink that reads Pango markup escapes there,
/// after this.
public nonisolated enum ShownTitle {
    /// The most of a title any label shows, in Unicode scalars: a long line
    /// in a window title, far past what a tab or a row shows before it
    /// ellipsizes. Longer is cut, with an ellipsis, to this many.
    public static let maximumScalars = 200
    /// The most of a title read before it is cleaned or cut, in UTF-8
    /// bytes: at least `maximumScalars` scalars of any script, since none
    /// takes more than four bytes, so the cut always shows.
    public static let maximumBytes = 1024

    /// `text`, written by a person or a program, as one line.
    public static func prose(_ text: String) -> String {
        shown(text, UntrustedText.singleLineProse)
    }

    /// The file name `text` as one line.
    public static func name(_ text: String) -> String {
        shown(text, UntrustedText.singleLine)
    }

    /// `text` itself, uncleaned, but no more of it than `maximumBytes`: for
    /// what works on the real string rather than showing it — the palette's
    /// search — so a title of megabytes is not scored whole. Never for a
    /// rename field: what it is filled with, a commit makes the name.
    public static func bounded(_ text: String) -> String {
        UntrustedText.prefix(text, maxBytes: maximumBytes)
    }

    /// Cut first, cleaned after: the cleaning judges each joiner, selector
    /// and tag by what is beside it, so one left at the cut is judged with
    /// nothing after it and shown, never kept invisible at the end.
    private static func shown(_ text: String, _ form: (String) -> String) -> String {
        let read = UntrustedText.prefix(text, maxBytes: maximumBytes)
        guard UntrustedText.isLonger(read, thanScalars: maximumScalars) else { return form(read) }
        return form(UntrustedText.prefix(read, maxScalars: maximumScalars - 1)) + "…"
    }
}

extension PaneContent {
    /// `title` as a label shows it: a terminal's and a page's as prose, a
    /// file's, a diff's and a comparison's — a file name — strictly.
    public var shownTitle: String {
        switch self {
        case .session, .browser: ShownTitle.prose(title)
        case .file, .diff, .compare: ShownTitle.name(title)
        }
    }
}

extension PaneTab {
    /// `displayTitle` as a label shows it: the user's name for the tab as
    /// prose, else the focused content's `shownTitle`.
    public var shownTitle: String? {
        if let customName, !customName.isEmpty { return ShownTitle.prose(customName) }
        return focusedContent?.shownTitle
    }
}

extension Project {
    /// `name` as a label shows it. The user's name, or the selected
    /// terminal's title, or "Project N": prose, whichever it is.
    public var shownName: String { ShownTitle.prose(name) }
}

extension TerminalSession {
    /// `title` as a label shows it.
    public var shownTitle: String { ShownTitle.prose(title) }
}
