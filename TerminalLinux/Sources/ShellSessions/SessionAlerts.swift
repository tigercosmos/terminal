//
//  SessionAlerts.swift
//  TerminalLinux
//
//  Ported from `terminalDidRingBell` and `terminalDidRequestDesktopNotification`
//  in terminal/TerminalSession.swift and from
//  terminal/TerminalNotificationService.swift at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import CGtk
import Foundation
import GtkInterop
import WorkspaceModel

/// What the desktop does for a session alert: sound the bell, and post or
/// withdraw a notification. A value rather than calls made in place, so a
/// check can record instead of beeping or notifying the desktop it runs
/// beside.
public struct SessionAlertEffects {
    /// `widget` is the window, for the display and its bell settings; nil
    /// when there is none.
    public var ringBell: @MainActor (_ widget: UnsafeMutablePointer<GtkWidget>?) -> Void
    /// `id` names the notification, so a later one with the same id replaces
    /// it; `sessionID` is what activating it should reveal.
    public var postNotification: @MainActor (_ id: String, _ title: String, _ body: String, _ sessionID: UUID) -> Void

    public init(
        ringBell: @escaping @MainActor (_ widget: UnsafeMutablePointer<GtkWidget>?) -> Void,
        postNotification: @escaping @MainActor (_ id: String, _ title: String, _ body: String, _ sessionID: UUID) -> Void
    ) {
        self.ringBell = ringBell
        self.postNotification = postNotification
    }

    /// `gtk_widget_error_bell`, which honours the desktop's own bell setting,
    /// and a `GNotification` through `application` whose default action is
    /// `app.reveal-session` with the session's ID.
    ///
    /// GNOME Shell drops a notification whose app has no installed
    /// `<application id>.desktop`, and a click reaches the app over D-Bus
    /// only when it is unique and registered — both the window shell's to
    /// arrange.
    ///
    /// The body is escaped where the desktop's server reads it as markup
    /// (`NotificationBodyMarkup`) — or where it is not known yet: asked at
    /// the first notification, and again later while unanswered.
    public static func desktop(application: UnsafeMutablePointer<GApplication>) -> Self {
        let server = NotificationBodyMarkup.Answer()
        return Self(
            ringBell: { widget in
                guard let widget else { return }
                gtk_widget_error_bell(widget)
            },
            postNotification: { id, title, body, sessionID in
                guard let notification = g_notification_new(title) else { return }
                let isMarkup = server.isMarkup { NotificationBodyMarkup.isRead(by: application) }
                g_notification_set_body(notification, NotificationBodyMarkup.shown(body, isMarkup: isMarkup))
                g_notification_set_default_action_and_target_value(
                    notification, "app.\(SessionAlerts.revealActionName)",
                    g_variant_new_string(sessionID.uuidString)
                )
                g_application_send_notification(application, id, notification)
                g_object_unref(UnsafeMutableRawPointer(notification))
            }
        )
    }
}

/// Turns the workspace's `alerts` into what the desktop does, as the macOS
/// `TerminalSession` does on each bell and OSC 9/777 request:
///
/// - A bell always sounds. When its pane does not have the keyboard, it also
///   posts "Terminal bell", so a bell in a tab not shown is not missed.
/// - A notification a program asks for is posted as asked, titled
///   "Terminal" with the program's text as its body — the body, or the
///   title when the program gave only one — shown as every label shows a
///   title (`ShownTitle.prose`).
///
/// Activating a notification runs `app.reveal-session` with the session's
/// ID, which this installs on the application: the session's project, tab
/// and pane are selected and the window presented. One notification per
/// session is kept — each replaces the last — so a program ringing in a loop
/// cannot pile up a storm in the notification list.
///
/// Ownership: the app owns this for the life of the workspace. The action
/// it adds to the application holds it weakly.
///
/// Threading: main actor.
public final class SessionAlerts {
    /// `app.reveal-session`, taking the session's UUID as a string.
    public static let revealActionName = "reveal-session"

    public let workspace: Workspace
    public var effects: SessionAlertEffects
    /// The window to beep at and to present when a notification is
    /// activated. Asked each time: the window can be rebuilt.
    public var window: @MainActor () -> UnsafeMutablePointer<GtkWindow>?

    private var subscription: AnyCancellable?

    /// - Parameters:
    ///   - application: where `app.reveal-session` is installed; nil installs
    ///     none.
    public init(
        workspace: Workspace, application: UnsafeMutablePointer<GApplication>?,
        effects: SessionAlertEffects, window: @escaping @MainActor () -> UnsafeMutablePointer<GtkWindow>?
    ) {
        self.workspace = workspace
        self.effects = effects
        self.window = window
        // Delivered synchronously on the main actor, per `Workspace.alerts`.
        subscription = workspace.alerts.sink { [weak self] alert in
            MainActor.assumeIsolated { self?.handle(alert) }
        }
        if let application { installRevealAction(on: application) }
    }

    func handle(_ alert: SessionAlert) {
        switch alert {
        case let .bell(sessionID, paneHasFocus):
            effects.ringBell(window().map { terminal_gtk_widget(UnsafeMutableRawPointer($0)) })
            // macOS also bounces the Dock icon when the app is inactive.
            // GTK 4 has no urgency hint to set; the notification is the
            // whole of it here.
            guard !paneHasFocus else { return }
            post(SessionText.bellNotification, for: sessionID)
        case let .notification(sessionID, title, body):
            post(body.isEmpty ? title : body, for: sessionID)
        }
    }

    /// `message` as every label shows a title (`ShownTitle.prose`): a
    /// program in the pane wrote it, and the desktop's notification list
    /// would otherwise draw its bidirectional overrides and invisible
    /// characters as themselves, and all of a body of megabytes.
    private func post(_ message: String, for sessionID: UUID) {
        effects.postNotification(
            "session-\(sessionID.uuidString)", SessionText.appName, ShownTitle.prose(message), sessionID
        )
    }

    // MARK: - Revealing

    /// Selects session `id`'s project, tab and pane and presents the window
    /// — the macOS `TerminalManager.revealSession`. A session that has closed
    /// since presents the window alone. Returns whether the session was
    /// found.
    @discardableResult
    public func reveal(sessionID: UUID) -> Bool {
        let found = workspace.revealSession(id: sessionID)
        if found, let session = workspace.focusedSession, session.id == sessionID {
            session.surface?.focus()
        }
        if let window = window() { gtk_window_present(window) }
        return found
    }

    private func installRevealAction(on application: UnsafeMutablePointer<GApplication>) {
        let type = g_variant_type_new("s")
        let action = g_simple_action_new(Self.revealActionName, type)!
        g_variant_type_free(type)
        GObjectSignal.onActionActivate(UnsafeMutableRawPointer(action)) { [weak self] parameter in
            // GIO has checked the parameter is a string; whether it names a
            // session is checked here, since anyone on the bus can send one.
            guard let self, let parameter, let text = g_variant_get_string(parameter, nil),
                  let id = UUID(uuidString: String(cString: text))
            else { return }
            reveal(sessionID: id)
        }
        g_action_map_add_action(
            terminal_g_action_map(UnsafeMutableRawPointer(application)), terminal_g_action(UnsafeMutableRawPointer(action))
        )
        // The application holds the action from here on.
        g_object_unref(UnsafeMutableRawPointer(action))
    }
}
