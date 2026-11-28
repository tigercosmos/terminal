//
//  NotificationBodyMarkup.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkInterop

/// Whether the desktop's notification server reads a notification's body
/// as markup, and the body as it must be sent so that it reads as the text
/// it is.
///
/// GLib — 2.72, Ubuntu 22.04's — sends a `GNotification` through
/// `org.gtk.Notifications` when that name has an owner on the session bus:
/// GNOME Shell's, which shows the body as text. Otherwise it sends it through
/// `org.freedesktop.Notifications` exactly as given (a probe on a private
/// bus saw `<b>bold</b> &` arrive unchanged), and a freedesktop server that
/// lists `body-markup` among its capabilities — most outside GNOME — reads
/// it as markup: a program's `<b>`, `<a href>` or `<img src>` would restyle
/// the notification or link out of it, and a lone `<` would blank it. So
/// the body is escaped for such a server, and left alone for the others,
/// which would show `&lt;` as it is.
///
/// Inside a sandbox (or with `GTK_USE_PORTAL=1`) GLib uses the portal
/// instead, which this does not ask about; Terminal is not run in one.
///
/// Fails closed: until the bus has answered, the body is escaped — at
/// worst a server showing text shows `&lt;`, never a server reading markup
/// reading a program's. An answer is kept for the app's life (a server
/// replaced mid-session is not noticed); a question that went unanswered
/// is asked again at a later notification, after `Answer.retryDelay`.
enum NotificationBodyMarkup {
    /// What the bus answered, and when to ask again after it did not.
    ///
    /// The question is synchronous, on the main thread: up to two calls of
    /// 500 ms each. Answered, it is never asked again. Unanswered, it is
    /// asked at most once per `retryDelay` — 5 s doubling to 5 minutes —
    /// so a dead or hung bus stalls the main thread for up to 1 s at the
    /// first notification and then at most once every few minutes, never
    /// at every notification.
    final class Answer {
        private(set) var readsMarkup: Bool?
        private var failures = 0
        private var retryAt: ContinuousClock.Instant?

        /// Whether to send the body escaped now: the bus's answer, asked
        /// through `ask` when there is none and the last unanswered
        /// question is `retryDelay` old; true while there is none.
        func isMarkup(now: ContinuousClock.Instant = .now, ask: () -> Bool?) -> Bool {
            if let readsMarkup { return readsMarkup }
            if let retryAt, now < retryAt { return true }
            if let answer = ask() {
                readsMarkup = answer
                return answer
            }
            failures += 1
            retryAt = now + Self.retryDelay(afterFailures: failures)
            return true
        }

        /// 5 s after the first unanswered question, doubling, at most
        /// 5 minutes.
        static func retryDelay(afterFailures failures: Int) -> Duration {
            .seconds(min(5 << min(max(failures - 1, 0), 6), 300))
        }
    }

    /// The rule, apart from the bus.
    static func isRead(gtkNotificationsOwned: Bool, capabilities: [String]) -> Bool {
        !gtkNotificationsOwned && capabilities.contains("body-markup")
    }

    /// `body` as sent to a server that reads markup when `isMarkup`.
    static func shown(_ body: String, isMarkup: Bool) -> String {
        isMarkup ? Widgets.markupEscaped(body) : body
    }

    /// Asks the session bus, on the application's own connection, what
    /// GLib's choice of route will find: whether `org.gtk.Notifications`
    /// has an owner, and if not, the freedesktop server's capabilities.
    /// Nil when either question goes unanswered — no connection, an error,
    /// no reply within `timeout` milliseconds, no freedesktop server — which
    /// `Answer` treats as markup.
    static func isRead(by application: UnsafeMutablePointer<GApplication>, timeout: Int32 = 500) -> Bool? {
        guard let bus = g_application_get_dbus_connection(application) else { return nil }
        var name: OpaquePointer? = g_variant_new_string("org.gtk.Notifications")
        let owned = call(
            bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner",
            g_variant_new_tuple(&name, 1), replyType: "(b)", timeout: timeout
        ).map { reply in
            defer { g_variant_unref(reply) }
            let child = g_variant_get_child_value(reply, 0)
            defer { g_variant_unref(child) }
            return g_variant_get_boolean(child) != 0
        }
        guard let owned else { return nil }
        guard !owned else { return false }
        let capabilities = call(
            bus, "org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications",
            "GetCapabilities", nil, replyType: "(as)", timeout: timeout
        ).map { reply -> [String] in
            defer { g_variant_unref(reply) }
            let child = g_variant_get_child_value(reply, 0)
            defer { g_variant_unref(child) }
            var count: gsize = 0
            guard let strings = g_variant_get_strv(child, &count) else { return [] }
            defer { g_free(UnsafeMutableRawPointer(mutating: strings)) }
            return (0..<Int(count)).compactMap { strings[$0].map { String(cString: $0) } }
        }
        guard let capabilities else { return nil }
        return isRead(gtkNotificationsOwned: false, capabilities: capabilities)
    }

    /// A method call's reply of `replyType`, or nil for an error or no
    /// answer in time. Takes over a floating `parameters`.
    private static func call(
        _ bus: OpaquePointer, _ destination: String, _ path: String, _ interface: String, _ method: String,
        _ parameters: OpaquePointer?, replyType: String, timeout: Int32
    ) -> OpaquePointer? {
        let type = g_variant_type_new(replyType)
        defer { g_variant_type_free(type) }
        var error: UnsafeMutablePointer<GError>?
        let reply = g_dbus_connection_call_sync(
            bus, destination, path, interface, method, parameters, type, G_DBUS_CALL_FLAGS_NONE, timeout, nil, &error
        )
        if let error { g_error_free(error) }
        return reply
    }
}
