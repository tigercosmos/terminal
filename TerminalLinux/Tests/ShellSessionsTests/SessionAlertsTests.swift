//
//  SessionAlertsTests.swift
//  TerminalLinux
//

import Foundation
import Testing
import WorkspaceModel

@testable import ShellSessions

/// What a program's OSC 9 or 777 notification becomes on the desktop: its
/// text as every label shows a title (`ShownTitle.prose`), never raw.
struct SessionAlertsTests {
    private final class Posted {
        var notifications: [(title: String, body: String)] = []
    }

    private func makeAlerts() -> (SessionAlerts, Posted) {
        let posted = Posted()
        let effects = SessionAlertEffects(
            ringBell: { _ in },
            postNotification: { _, title, body, _ in posted.notifications.append((title, body)) }
        )
        let alerts = SessionAlerts(workspace: Workspace(), application: nil, effects: effects, window: { nil })
        return (alerts, posted)
    }

    @Test func aProgramsNotificationIsShownNeverRaw() throws {
        let (alerts, posted) = makeAlerts()
        let id = UUID()

        alerts.handle(.notification(sessionID: id, title: "", body: "build\u{202E} done ✔️"))
        #expect(posted.notifications.last?.body == "build\u{FFFD} done ✔️")
        #expect(posted.notifications.last?.title == SessionText.appName, "titled Terminal, as on macOS")

        // A title alone is the body, shown the same way.
        alerts.handle(.notification(sessionID: id, title: "x\u{200B}y", body: ""))
        #expect(posted.notifications.last?.body == "x\u{FFFD}y")

        alerts.handle(.notification(sessionID: id, title: "", body: String(repeating: "z", count: 1_000_000)))
        let long = try #require(posted.notifications.last?.body)
        #expect(long.unicodeScalars.count == ShownTitle.maximumScalars && long.hasSuffix("…"))
    }

    /// The body goes escaped only to a freedesktop server that reads
    /// markup — GLib's route when nothing owns `org.gtk.Notifications` —
    /// and as text to GNOME Shell's, which would show `&lt;` as it is.
    @Test func theBodyIsEscapedOnlyWhereTheServerReadsMarkup() {
        let markup = ["actions", "body", "body-markup"]
        #expect(NotificationBodyMarkup.isRead(gtkNotificationsOwned: false, capabilities: markup))
        #expect(!NotificationBodyMarkup.isRead(gtkNotificationsOwned: true, capabilities: markup), "GNOME Shell's route")
        #expect(!NotificationBodyMarkup.isRead(gtkNotificationsOwned: false, capabilities: ["body"]))
        #expect(!NotificationBodyMarkup.isRead(gtkNotificationsOwned: false, capabilities: []), "no server answered")

        let body = #"<b>bold</b> & <a href="file:///etc">link</a>"#
        #expect(NotificationBodyMarkup.shown(body, isMarkup: true)
            == "&lt;b&gt;bold&lt;/b&gt; &amp; &lt;a href=&quot;file:///etc&quot;&gt;link&lt;/a&gt;")
        #expect(NotificationBodyMarkup.shown(body, isMarkup: false) == body)
    }

    /// Until the bus answers, the body goes escaped, and an unanswered
    /// question is asked again — no sooner than its delay, so a dead bus
    /// is not asked at every notification. An answer is kept.
    @Test func anUnansweredQuestionEscapesAndIsAskedAgainLater() {
        let answer = NotificationBodyMarkup.Answer()
        let start = ContinuousClock.now
        var asked = 0
        var reply: Bool?
        func isMarkup(after seconds: Int) -> Bool {
            answer.isMarkup(now: start + .seconds(seconds)) {
                asked += 1
                return reply
            }
        }

        #expect(isMarkup(after: 0), "no answer: escaped")
        #expect(asked == 1)
        #expect(isMarkup(after: 4), "still escaped within the delay")
        #expect(asked == 1, "and not asked again within it")
        #expect(isMarkup(after: 5) && asked == 2, "asked again after 5 s")
        #expect(isMarkup(after: 14) && asked == 2, "the next delay is 10 s")
        reply = false
        #expect(!isMarkup(after: 15) && asked == 3, "a server showing text, once it answers")
        reply = true
        #expect(!isMarkup(after: 1_000) && asked == 3, "an answer is kept")

        let markup = NotificationBodyMarkup.Answer()
        #expect(markup.isMarkup(now: start) { true })
        #expect(markup.isMarkup(now: start + .seconds(1)) { Issue.record("asked again"); return false })

        #expect((1...9).map(NotificationBodyMarkup.Answer.retryDelay(afterFailures:))
            == [5, 10, 20, 40, 80, 160, 300, 300, 300].map { .seconds($0) })
    }
}
