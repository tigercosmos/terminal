//
//  WindowStateWriterTests.swift
//  TerminalLinux
//

import Testing

@testable import TerminalApp

/// The window-state file beside each saved snapshot: a write that changes
/// nothing is skipped, and one that failed is tried again with the next
/// save rather than taken as written.
struct WindowStateWriterTests {
    @Test func aFailedWriteIsRetriedWithTheNextSave() {
        var writer = WindowStateWriter()
        var one = WindowState()
        one.width = 1_000
        var attempts: [[WindowState]] = []
        var succeeds = false
        let save: ([WindowState]) -> Bool = { states in
            attempts.append(states)
            return succeeds
        }

        // The disk is full: nothing is written, and nothing is recorded.
        writer.write([one], with: save)
        #expect(attempts.count == 1 && writer.written == nil)
        // The same windows at the next save: tried again, and this time
        // it works.
        succeeds = true
        writer.write([one], with: save)
        #expect(attempts.count == 2 && writer.written == [one])
        // Unchanged since a write that worked: skipped.
        writer.write([one], with: save)
        #expect(attempts.count == 2)
        // A change is written.
        var two = WindowState()
        two.height = 700
        writer.write([one, two], with: save)
        #expect(attempts.count == 3 && writer.written == [one, two])
    }

    /// A window closed while the write failed: the file still holds both
    /// windows, so the one left must be written again even though it alone
    /// did not change.
    @Test func aWindowClosedDuringAFailedWriteIsWrittenOutLater() {
        var writer = WindowStateWriter()
        var first = WindowState()
        first.width = 800
        var second = WindowState()
        second.width = 1_200
        var file: [WindowState] = []
        var failing = false
        let save: ([WindowState]) -> Bool = { states in
            guard !failing else { return false }
            file = states
            return true
        }
        writer.write([first, second], with: save)
        failing = true
        writer.write([second], with: save)
        #expect(file == [first, second])
        failing = false
        writer.write([second], with: save)
        #expect(file == [second], "the first window's size must not stay in the file for the second")
    }
}
