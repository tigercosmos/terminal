//
//  QuitPromptTests.swift
//  TerminalLinux
//

import Testing

@testable import TerminalApp

/// A second Quit while the first is asking about unsaved documents brings
/// the question forward, never nothing — in the moment between two
/// windows' prompts too, when no prompt is open.
struct QuitPromptTests {
    final class Window {
        var isAsking: Bool

        init(asking: Bool) {
            isAsking = asking
        }
    }

    @Test func theWindowWithThePromptComesForward() {
        let first = Window(asking: false)
        let second = Window(asking: true)
        #expect(AppShell.windowToRaise(quitIsOn: first, open: [first, second], isAsking: \.isAsking) === second)
        first.isAsking = true
        #expect(AppShell.windowToRaise(quitIsOn: first, open: [second, first], isAsking: \.isAsking) === first)
    }

    /// Between two prompts nothing is asking: the window the quit is on,
    /// whose prompt comes up next, rather than a Quit that does nothing.
    @Test func betweenTwoPromptsTheWindowTheQuitIsOnComesForward() {
        let first = Window(asking: false)
        let second = Window(asking: false)
        #expect(AppShell.windowToRaise(quitIsOn: second, open: [first, second], isAsking: \.isAsking) === second)
        #expect(AppShell.windowToRaise(quitIsOn: nil, open: [first, second], isAsking: \.isAsking) == nil)
    }
}
