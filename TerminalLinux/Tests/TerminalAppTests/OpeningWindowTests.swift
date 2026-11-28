//
//  OpeningWindowTests.swift
//  TerminalLinux
//

import Testing

@testable import TerminalApp

/// The window New Window opened is the front one on the app's word only
/// until something says the keys come from elsewhere — never indefinitely,
/// as when the desktop refuses it the keyboard and nothing ever becomes
/// active again.
struct OpeningWindowTests {
    final class Window {}

    @Test func inputInAnotherWindowEndsIt() {
        let old = Window()
        let new = Window()
        var opening = OpeningWindow<Window>()
        opening.opened(new)
        let endedBySelf = opening.end(for: new)
        #expect(!endedBySelf && opening.window === new, "input in the new window itself keeps it")
        let endedByOther = opening.end(for: old)
        #expect(endedByOther && opening.window == nil, "a key in the window that kept the keyboard ends it")
        let again = opening.end(for: old)
        #expect(!again, "once")
    }

    @Test func theLimitEndsItWithNoInputAtAll() {
        let first = Window()
        let second = Window()
        var opening = OpeningWindow<Window>()
        opening.opened(first)
        // A later New Window's own limit is that window's.
        opening.opened(second)
        let firstLimit = opening.timedOut(first)
        #expect(!firstLimit && opening.window === second)
        let secondLimit = opening.timedOut(second)
        #expect(secondLimit && opening.window == nil)
        let again = opening.timedOut(second)
        #expect(!again)
    }

    @Test func itNeverKeepsAClosedWindow() {
        var opening = OpeningWindow<Window>()
        do {
            let gone = Window()
            opening.opened(gone)
        }
        #expect(opening.window == nil)
    }
}
