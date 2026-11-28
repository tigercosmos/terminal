//
//  LinkActions.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkInterop
import PaneClipboardGtk

/// What a followed link does once the pane's pointer handling has decided
/// what it is: the two halves of the macOS `TerminalSession`'s
/// `terminalDidRequestOpenURL` that need the desktop — asking before a URL
/// that may launch an application, and showing a file in the file manager.
///
/// Terminal output is untrusted, so neither half ever hands a file to an
/// application: a URL outside the browser is opened only after the user has
/// seen where it really leads, and a file is only ever selected in its
/// folder.
enum LinkActions {
    // MARK: - Asking before a URL opens

    /// Asks whether to open `url`, showing the URL itself rather than the
    /// text that was clicked, and runs `open` only if the user agrees.
    /// Escape, closing the dialog and the window going away all refuse.
    static func confirm(
        _ url: URL, over window: UnsafeMutablePointer<GtkWindow>?, open: @escaping @MainActor () -> Void
    ) {
        let dialogWidget = terminal_message_dialog_new(
            window, SessionText.unsafeLinkTitle, SessionText.unsafeLinkMessage
        )!
        let dialog = terminal_gtk_dialog(dialogWidget)!
        // Refusing first, so the affirmative button sits at the end of the
        // row where GNOME puts it. Return opens, as the first button of the
        // macOS alert does.
        gtk_dialog_add_button(dialog, SessionText.cancel, GTK_RESPONSE_CANCEL.rawValue)
        gtk_dialog_add_button(dialog, SessionText.openLink, GTK_RESPONSE_ACCEPT.rawValue)
        gtk_dialog_set_default_response(dialog, GTK_RESPONSE_ACCEPT.rawValue)
        gtk_window_set_resizable(terminal_gtk_window(dialogWidget), 0)

        if let messageArea = gtk_message_dialog_get_message_area(terminal_gtk_message_dialog(dialogWidget)) {
            // A label, not markup: the URL is shown character for character,
            // with any control character as a visible picture.
            let destination = gtk_label_new(
                PaneClipboardPolicy.visibleControlCharacters(in: url.absoluteString)
            )!
            let label = terminal_gtk_label(destination)
            gtk_label_set_selectable(label, 1)
            gtk_label_set_wrap(label, 1)
            gtk_label_set_wrap_mode(label, PANGO_WRAP_CHAR)
            gtk_label_set_max_width_chars(label, 60)
            gtk_label_set_xalign(label, 0)
            gtk_widget_add_css_class(destination, "monospace")
            gtk_box_append(terminal_gtk_box(messageArea), destination)
        }

        GObjectSignal.onResponse(dialogWidget) { response in
            // Destroyed before opening: a handler the desktop shows lands
            // above the terminal, not above a dialog on its way out.
            gtk_window_destroy(terminal_gtk_window(dialogWidget))
            if response == GTK_RESPONSE_ACCEPT.rawValue { open() }
        }
        gtk_window_present(terminal_gtk_window(dialogWidget))
    }

    // MARK: - Showing a file

    /// Selects `file` in the desktop's file manager — the macOS
    /// `activateFileViewerSelecting` — through the `org.freedesktop.FileManager1`
    /// interface Nautilus, Nemo, Dolphin and Thunar all answer. `fallback`
    /// runs when nothing on the session bus does.
    static func reveal(
        _ file: URL, application: UnsafeMutablePointer<GApplication>,
        fallback: @escaping @MainActor () -> Void
    ) {
        // The application's own connection: it registered on the session bus
        // at startup, so there is nothing to connect and nothing to block on.
        guard let bus = g_application_get_dbus_connection(application) else { return fallback() }
        let parameters = file.absoluteString.withCString { uri -> OpaquePointer? in
            var uris: [UnsafePointer<CChar>?] = [uri]
            // `(as, s)`: the files, and a startup-notification ID the app
            // has none of.
            var children: [OpaquePointer?] = [g_variant_new_strv(&uris, 1), g_variant_new_string("")]
            return g_variant_new_tuple(&children, 2)
        }
        let box = Unmanaged.passRetained(RevealFallbackBox(fallback)).toOpaque()
        // The call takes over the floating `parameters`.
        g_dbus_connection_call(
            bus, "org.freedesktop.FileManager1", "/org/freedesktop/FileManager1",
            "org.freedesktop.FileManager1", "ShowItems", parameters, nil,
            G_DBUS_CALL_FLAGS_NONE, -1, nil, revealFinishedThunk, box
        )
    }
}

private final class RevealFallbackBox {
    let fallback: @MainActor () -> Void

    init(_ fallback: @escaping @MainActor () -> Void) {
        self.fallback = fallback
    }
}

/// The `GAsyncReadyCallback` of the `ShowItems` call. GDBus completes on the
/// thread-default main context of the caller, which is the main loop.
private nonisolated func revealFinishedThunk(
    _ source: UnsafeMutablePointer<GObject>?, _ result: OpaquePointer?, _ data: gpointer?
) {
    guard let data else { return }
    let box = Unmanaged<RevealFallbackBox>.fromOpaque(data).takeRetainedValue()
    var error: UnsafeMutablePointer<GError>?
    let reply = g_dbus_connection_call_finish(OpaquePointer(source), result, &error)
    if let reply { g_variant_unref(reply) }
    guard let error else { return }
    g_error_free(error)
    MainActor.assumeIsolated { box.fallback() }
}
