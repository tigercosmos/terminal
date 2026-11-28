//
//  TerminalSurfaceEffects.swift
//  TerminalLinux
//

import CGtk
import Foundation

/// Where a terminal's links leave the app: the desktop's URL handler, the
/// prompt before a URL that may launch an application, and the file manager.
///
/// A value rather than calls made in place, so a check can put recorders
/// here and never hand a URL or a file to the desktop it runs beside.
/// `desktop` is what the app uses.
///
/// Each closure gets the window the terminal is in, nil while it is in none,
/// for parenting a prompt or a portal dialog.
public struct TerminalSurfaceEffects {
    public typealias Window = UnsafeMutablePointer<GtkWindow>

    /// An `http`, `https` or `mailto` link: opened without asking, as on
    /// macOS (`PaneLinkTarget.directlyOpenableSchemes`).
    public var openURL: @MainActor (_ url: URL, _ window: Window?) -> Void
    /// Any other URL: show the user the real destination and call `open`
    /// only if they agree. `open` is the same way out as `openURL`.
    public var confirmURL: @MainActor (_ url: URL, _ window: Window?, _ open: @escaping @MainActor () -> Void) -> Void
    /// A link resolving to a file or directory that exists here: select it
    /// in the file manager. Never opened with an application — terminal
    /// output is untrusted.
    public var revealFile: @MainActor (_ file: URL, _ window: Window?) -> Void

    public init(
        openURL: @escaping @MainActor (_ url: URL, _ window: Window?) -> Void,
        confirmURL: @escaping @MainActor (_ url: URL, _ window: Window?, _ open: @escaping @MainActor () -> Void) -> Void,
        revealFile: @escaping @MainActor (_ file: URL, _ window: Window?) -> Void
    ) {
        self.openURL = openURL
        self.confirmURL = confirmURL
        self.revealFile = revealFile
    }

    /// The desktop: `gtk_show_uri`, a `GtkMessageDialog` before an unusual
    /// scheme, and `org.freedesktop.FileManager1.ShowItems`, falling back to
    /// opening the file's folder when no file manager answers.
    public static var desktop: Self {
        Self(
            openURL: { url, window in
                gtk_show_uri(window, url.absoluteString, guint32(GDK_CURRENT_TIME))
            },
            confirmURL: { url, window, open in
                LinkActions.confirm(url, over: window, open: open)
            },
            revealFile: { file, window in
                // No file manager on the bus: the folder, which the desktop
                // always has a handler for, rather than the file, which would
                // be handed to whatever application claims its type.
                let showFolder: @MainActor () -> Void = {
                    gtk_show_uri(window, file.deletingLastPathComponent().absoluteString, guint32(GDK_CURRENT_TIME))
                }
                guard let window, let application = gtk_window_get_application(window) else { return showFolder() }
                LinkActions.reveal(
                    file, application: terminal_gtk_application(UnsafeMutableRawPointer(application)),
                    fallback: showFolder
                )
            }
        )
    }
}
