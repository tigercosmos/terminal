//
//  FilesText.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TerminalResources

/// Every string the Files panel shows. Keys are the macOS app's English text
/// (`terminal/Localizable.xcstrings`) wherever macOS shows the same thing, so
/// its translations carry over; the ones it lacks are marked.
enum FilesText {
    // MARK: Row menu

    static var open: String {
        AppLocalization.string("Open", comment: "File tree context menu item that opens a file in a tab.")
    }

    static var openToSide: String {
        AppLocalization.string("Open to the Side", comment: "File tree context menu item that opens a file beside the focused pane.")
    }

    static var openInDefaultApp: String {
        AppLocalization.string("Open in Default App", comment: "File tree context menu item that opens a file with the desktop's default application.")
    }

    /// macOS says "Reveal in Finder"; there is no Finder here. Not in the
    /// macOS catalog.
    static var revealInFileManager: String {
        AppLocalization.string("Reveal in File Manager", comment: "File tree item and header button that shows the file in the desktop's file manager.")
    }

    static var copyPath: String {
        AppLocalization.string("Copy Path", comment: "File tree context menu item that copies the row's absolute path.")
    }

    static var copyPathWithHost: String {
        AppLocalization.string("Copy Path with Host", comment: "File tree context menu item that copies host:path for a file on another machine.")
    }

    static var cdHere: String {
        AppLocalization.string("cd Here", comment: "File tree context menu item that types cd and the folder's path into the terminal.")
    }

    static var newFile: String {
        AppLocalization.string("New File…", comment: "File tree context menu item that starts naming a new file in the folder.")
    }

    static var newFolder: String {
        AppLocalization.string("New Folder…", comment: "File tree context menu item that starts naming a new folder in the folder.")
    }

    static var rename: String {
        AppLocalization.string("Rename", comment: "File tree context menu item that edits the row's name in place.")
    }

    static var moveToTrash: String {
        AppLocalization.string("Move to Trash", comment: "File tree context menu item that moves the file or folder to the Trash.")
    }

    // MARK: Inline fields

    static var name: String {
        AppLocalization.string("Name", comment: "Placeholder of the inline field that renames a file tree row.")
    }

    static var fileName: String {
        AppLocalization.string("File name", comment: "Placeholder of the inline field that names a new file.")
    }

    static var folderName: String {
        AppLocalization.string("Folder name", comment: "Placeholder of the inline field that names a new folder.")
    }

    // MARK: States

    static var connecting: String {
        AppLocalization.string("Connecting…", comment: "Files panel while the first listing from a remote host is on its way.")
    }

    /// macOS's generic "Loading…": its tree is read on the main thread and
    /// never shows this state; here a large local folder is read on a worker.
    static var loading: String {
        AppLocalization.string("Loading…", comment: "Files panel while a large local folder is still being read.")
    }

    static var unreachable: String {
        AppLocalization.string("Terminal couldn’t read files on this host.", comment: "Files panel when the remote host could not be listed.")
    }

    static var tryAgain: String {
        AppLocalization.string("Try Again", comment: "Button that retries listing a remote host's files.")
    }

    /// Not in the macOS catalog: macOS keeps the last tree on screen when
    /// there is nothing to follow, which here would be a tree from a project
    /// that is no longer selected.
    static var nothingToFollow: String {
        AppLocalization.string("Open a terminal to browse its files.", comment: "Files panel when no project or terminal is open.")
    }

    // MARK: Spoken

    static var protectedFolder: String {
        AppLocalization.string("protected folder", comment: "Spoken after a file tree row's name for a folder Terminal is not allowed to read.")
    }

    // MARK: Header badges

    static var sshBadge: String {
        AppLocalization.string("ssh", comment: "Files header badge: the file tree is showing the host the terminal has connected to.")
    }

    static var sshBadgeDescription: String {
        AppLocalization.string("Showing files on the host this terminal is connected to", comment: "Spoken for the Files header's ssh badge.")
    }

    static var worktreeBadge: String {
        AppLocalization.string("worktree", comment: "Files header badge: the panels follow a Git worktree the terminal’s foreground job moved to.")
    }

    static var worktreeBadgeDescription: String {
        AppLocalization.string("Following the terminal job’s worktree", comment: "Spoken for the Files header's worktree badge.")
    }

    static var jobBadge: String {
        AppLocalization.string("job", comment: "Files header badge: the panels follow a directory the terminal’s foreground job moved to, outside any worktree of the shell’s repository.")
    }

    static var jobBadgeDescription: String {
        AppLocalization.string("Following the terminal job’s directory", comment: "Spoken for the Files header's job badge.")
    }

    // MARK: Refusals

    /// Not in the macOS catalog: macOS types any path. Here a path holding a
    /// control character is never typed — see `PanelServices.insertInTerminal`.
    static func cannotTypePath(_ name: String) -> String {
        AppLocalization.string(
            "“\(name)” can’t be typed into the terminal: its path contains a control character.",
            comment: "Toast when cd Here refuses a folder whose path holds a newline or another control character. The placeholder is the folder's name."
        )
    }

    /// Not in the macOS catalog.
    static var noTerminal: String {
        AppLocalization.string("There is no terminal to run cd in.", comment: "Toast when cd Here finds the followed terminal closed.")
    }

    // MARK: Git decorations

    static func decorationName(_ decoration: GitStatusModel.FileDecoration) -> String {
        switch decoration {
        case .modified: AppLocalization.string("Modified", comment: "Spoken Git status of a file tree row.")
        case .added: AppLocalization.string("Added", comment: "Spoken Git status of a file tree row.")
        case .untracked: AppLocalization.string("Untracked", comment: "Spoken Git status of a file tree row.")
        case .deleted: AppLocalization.string("Deleted", comment: "Spoken Git status of a file tree row.")
        case .renamed: AppLocalization.string("Renamed", comment: "Spoken Git status of a file tree row.")
        case .copied: AppLocalization.string("Copied", comment: "Spoken Git status of a file tree row.")
        case .conflict: AppLocalization.string("Conflict", comment: "Spoken Git status of a file tree row.")
        case .ignored: AppLocalization.string("Ignored", comment: "Spoken Git status of a file tree row.")
        }
    }
}
