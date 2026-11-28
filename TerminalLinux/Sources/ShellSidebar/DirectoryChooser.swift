//
//  DirectoryChooser.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkInterop

/// "Set Project Directory…": a folder picker, the macOS `NSOpenPanel` with
/// directories only.
///
/// `GtkFileChooserNative`, since GTK 4.6 has no `GtkFileDialog` (4.10): it
/// goes through the desktop's file chooser portal where there is one, and
/// falls back to GTK's own dialog where there is not.
enum DirectoryChooser {
    /// Shows the picker over `anchor`'s window, starting in `directory`, and
    /// calls `choose` with the chosen path — never on cancel.
    ///
    /// Ownership: the chooser is held by its own reference until it answers,
    /// and released from inside the response; `choose` is owned by that
    /// signal connection.
    static func present(
        title: String, from anchor: UnsafeMutablePointer<GtkWidget>, startingAt directory: String?,
        choose: @escaping @MainActor (String) -> Void
    ) {
        let window = gtk_widget_get_root(anchor).flatMap { root -> UnsafeMutablePointer<GtkWindow>? in
            terminal_object_is_a(UnsafeMutableRawPointer(root), gtk_window_get_type()) != 0
                ? terminal_gtk_window(UnsafeMutableRawPointer(root)) : nil
        }
        let native = gtk_file_chooser_native_new(
            title, window, GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER, SidebarText.choose, SidebarText.cancel
        )!
        let chooser = terminal_gtk_file_chooser(UnsafeMutableRawPointer(native))
        gtk_native_dialog_set_modal(terminal_gtk_native_dialog(UnsafeMutableRawPointer(native)), 1)
        if let directory, FileManager.default.fileExists(atPath: directory) {
            let folder = g_file_new_for_path(directory)
            gtk_file_chooser_set_current_folder(chooser, folder, nil)
            g_object_unref(UnsafeMutableRawPointer(folder))
        }
        GObjectSignal.onResponse(UnsafeMutableRawPointer(native)) { response in
            defer { g_object_unref(UnsafeMutableRawPointer(native)) }
            guard response == GTK_RESPONSE_ACCEPT.rawValue,
                  let file = gtk_file_chooser_get_file(chooser) else { return }
            defer { g_object_unref(UnsafeMutableRawPointer(file)) }
            guard let path = g_file_get_path(file) else { return }
            defer { g_free(path) }
            choose(String(cString: path))
        }
        gtk_native_dialog_show(terminal_gtk_native_dialog(UnsafeMutableRawPointer(native)))
    }
}
