//
//  InfoText.swift
//  TerminalLinux
//
//  The text of terminal/RightSidebarView.swift (`InfoPanel`,
//  `InfoProcessRow`, `InfoPortRow`) at c8401e4.
//

import Foundation
import TerminalCore
import TerminalResources

/// Every string the Info panel shows. Keys are the macOS panel's English
/// text (`terminal/Localizable.xcstrings`), so its translations carry over;
/// the ones macOS does not have are marked.
enum InfoText {
    // MARK: Header

    static var session: String {
        AppLocalization.string("Session", comment: "Info panel title when the shell's name is not known.")
    }

    static var refresh: String {
        AppLocalization.string("Refresh", comment: "Info panel header button that re-reads the processes and ports.")
    }

    /// Not in macOS, whose Info panel does not mention ssh: the processes
    /// listed are this machine's even while the terminal is on another.
    static func remoteSession(host: String) -> String {
        AppLocalization.string("This terminal is connected to \(host). The processes and ports below are on this machine.", comment: "Info panel note while the terminal is inside ssh. Placeholder: the host.")
    }

    // MARK: Directories

    static var currentDirectory: String {
        AppLocalization.string("CURRENT DIRECTORY", comment: "Info panel section with the shell's current directory.")
    }

    static var projectDirectory: String {
        AppLocalization.string("PROJECT DIRECTORY", comment: "Info panel section with the directory the project is pinned to.")
    }

    static var projectDirectoryAuto: String {
        AppLocalization.string("PROJECT DIRECTORY (AUTO)", comment: "Info panel section with the repository the shell is in.")
    }

    static var projectDirectoryWorktree: String {
        AppLocalization.string("PROJECT DIRECTORY (WORKTREE)", comment: "Info panel section with the worktree the terminal's foreground job moved to.")
    }

    static var projectDirectoryJob: String {
        AppLocalization.string("PROJECT DIRECTORY (JOB)", comment: "Info panel section with the directory the terminal's foreground job moved to.")
    }

    static var projectDirectoryHelp: String {
        AppLocalization.string("Files and Git anchor to this directory. When automatic, it follows the closest Git repository containing the shell’s current directory, or the one the terminal’s foreground job moved to — a coding agent that switched to its own worktree. A directory set manually from the project’s context menu is always used as-is.", comment: "Tooltip of the Info panel's project directory section.")
    }

    static var copyPath: String {
        AppLocalization.string("Copy Path", comment: "Info panel menu item and tooltip that copies a directory's path.")
    }

    static var copy: String {
        AppLocalization.string("Copy", comment: "Info panel button that copies a directory's path.")
    }

    /// macOS's button names the application, "Finder"; here it may be any
    /// file manager, so it names what it does. Not in the macOS catalog.
    static var reveal: String {
        AppLocalization.string("Reveal", comment: "Info panel button that shows a directory in the desktop's file manager.")
    }

    /// macOS's tooltip is "Open in Finder"; there is no Finder here.
    static var revealInFileManager: String {
        AppLocalization.string("Reveal in File Manager", comment: "File tree item and header button that shows the file in the desktop's file manager.")
    }

    /// "Open in VS Code".
    static func openIn(_ application: String) -> String {
        AppLocalization.string("Open in \(application)", comment: "Info panel tooltip of a button that opens the directory in an application. Placeholder: the application.")
    }

    // MARK: Sections

    static var processes: String {
        AppLocalization.string("PROCESSES", comment: "Info panel section listing the processes under the shell.")
    }

    static var noProcesses: String {
        AppLocalization.string("No running processes", comment: "Info panel placeholder when nothing runs under the shell.")
    }

    static var ports: String {
        AppLocalization.string("PORTS", comment: "Info panel section listing the TCP ports the shell's processes listen on.")
    }

    static var noPorts: String {
        AppLocalization.string("No listening ports", comment: "Info panel placeholder when no process listens on a port.")
    }

    /// Not in macOS, whose `ps` lists every process however many there are.
    static var moreProcesses: String {
        AppLocalization.string("More processes are running than are listed.", comment: "Info panel note under the process list when it stopped at its limit.")
    }

    /// Not in macOS, whose `lsof` reads every descriptor however many there are.
    static var morePorts: String {
        AppLocalization.string("Not every descriptor was read, so some ports may be missing.", comment: "Info panel note under the port list when it stopped at its limit of descriptors.")
    }

    /// Not in macOS, whose `lsof` asks the kernel for each socket.
    static var moreConnections: String {
        AppLocalization.string("Not every connection on this machine was read, so some ports may be missing.", comment: "Info panel note under the port list when the system's TCP tables were too long to read whole, or could not be read.")
    }

    /// The Git panel's accessible name for a section header, the same key.
    static func sectionLabel(_ title: String, count: Int) -> String {
        AppLocalization.string("\(title), \(count) items", comment: "Accessibility label of a Git panel section header.")
    }

    static var collapsed: String { AppLocalization.string("Collapsed", comment: "Accessibility value of a collapsed section.") }
    static var expanded: String { AppLocalization.string("Expanded", comment: "Accessibility value of an expanded section.") }

    // MARK: A process

    /// "3% · 11.8 MB": CPU and resident memory.
    static func usage(cpu: String, memory: String) -> String {
        AppLocalization.string("\(cpu)% · \(memory)", comment: "Info panel process row: percent CPU and resident memory.")
    }

    static var terminateProcess: String {
        AppLocalization.string("Terminate Process", comment: "Tooltip of the Info panel process row's button that sends SIGTERM.")
    }

    static var terminate: String {
        AppLocalization.string("Terminate", comment: "Info panel process menu item that sends SIGTERM.")
    }

    static var forceKill: String {
        AppLocalization.string("Force Kill", comment: "Info panel process menu item that sends SIGKILL.")
    }

    static var copyPID: String {
        AppLocalization.string("Copy PID", comment: "Info panel process menu item that copies the process ID.")
    }

    static var copyExecutablePath: String {
        AppLocalization.string("Copy Executable Path", comment: "Info panel process menu item that copies the executable's path.")
    }

    // MARK: A port

    /// "Open http://localhost:3000".
    static func open(_ url: String) -> String {
        AppLocalization.string("Open \(url)", comment: "Tooltip of an Info panel port row. Placeholder: the URL.")
    }

    static var openInBrowser: String {
        AppLocalization.string("Open in Browser", comment: "Info panel port menu item that opens the port in the browser.")
    }

    static var copyURL: String {
        AppLocalization.string("Copy URL", comment: "Info panel port menu item that copies the port's URL.")
    }

    static func killProcess(_ name: String) -> String {
        AppLocalization.string("Kill Process (\(name))", comment: "Info panel port menu item that terminates the listening process. Placeholder: its name.")
    }

    // MARK: Refusals

    /// Not in macOS, which signals whatever has the PID now.
    static func exited(_ name: String) -> String {
        AppLocalization.string("\(name) has already exited.", comment: "Toast when the Info panel was asked to end a process that is gone. Placeholder: the process name.")
    }

    /// Not in macOS.
    static func notOwned(_ name: String) -> String {
        AppLocalization.string("\(name) is not running as you, so Terminal left it alone.", comment: "Toast when the Info panel refuses to signal another user's or a set-user-ID process. Placeholder: the process name.")
    }

    /// Not in macOS: what failed on the way to the signal, and the system's
    /// reason.
    static func signalFailed(_ name: String, at step: SignalStep, reason: String) -> String {
        switch step {
        case .hold:
            AppLocalization.string("Terminal could not get hold of \(name) to signal it: \(reason)", comment: "Toast when opening a process handle (pidfd) for a signal failed. Placeholders: the process name, the system's reason.")
        case .probe:
            AppLocalization.string("Terminal could not check that \(name) is still running: \(reason)", comment: "Toast when the check that a process still runs, before signalling it, failed. Placeholders: the process name, the system's reason.")
        case .send:
            AppLocalization.string("Terminal could not signal \(name): \(reason)", comment: "Toast when sending a signal failed. Placeholders: the process name, the system's reason.")
        }
    }
}
