//
//  FocusRepairsTests.swift
//  TerminalLinux
//

import CGtk
import Glibc
import GtkTestSupport
import Testing

@testable import GtkInterop

/// The X clock comparison the user-time repair walks by: no window needed.
/// The repairs themselves need a real X server and a drop or a popover's
/// grab; the shell check exercises them (`ShellCheck+Review`, `+Small`,
/// `+Toolbar`).
struct FocusRepairsTests {
    @Test func laterFollowsTheWrappingThirtyTwoBitClock() {
        #expect(FocusRepairs.isLater(2_000, than: 1_000))
        #expect(!FocusRepairs.isLater(1_000, than: 2_000))
        #expect(!FocusRepairs.isLater(1_000, than: 1_000))
        // Just past the wrap is later than just before it.
        #expect(FocusRepairs.isLater(5, than: UInt32.max - 5))
        #expect(!FocusRepairs.isLater(UInt32.max - 5, than: 5))
        // A stray drop time a few hundred million ahead of a server clock
        // of minutes counts as later: GDK keeps it as the user time.
        #expect(FocusRepairs.isLater(788_493_376, than: 11_539_169))
    }
}

/// The hooks go in at launch, before any popover or surface exists, when a
/// bare `g_signal_lookup` answers 0 and adding a hook for it is a GLib
/// critical — which the shell check counts as a failure.
@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
@MainActor
struct FocusRepairsInstallTests {
    @Test func aSignalIsFoundBeforeItsClassHasAnInstance() {
        // A class nothing in these tests makes: its signals do not exist yet.
        let type = gtk_level_bar_get_type()
        let untouched = g_type_class_peek(type) == nil
        if untouched { #expect(g_signal_lookup("offset-changed", type) == 0) }
        #expect(FocusRepairs.signal("offset-changed", of: type) != nil)
        #expect(FocusRepairs.signal("no-such-signal", of: type) == nil)
    }

    @Test func installPutsInBothHooksOnce() {
        FocusRepairs.install()
        FocusRepairs.install()
        #expect(FocusRepairs.installedHooks == 2)
    }

    /// The closed hook runs for every popover in the process and repairs
    /// once more on the turn after. That second pass holds the popover
    /// weakly: one taken out of its window in between — its window
    /// destroyed at quit, say — goes at once, and the turn after skips it.
    @Test func theRepairOnTheTurnAfterLetsAPopoverOutOfItsWindowGo() {
        FocusRepairs.install()
        let window = gtk_window_new()!
        let box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        gtk_window_set_child(terminal_gtk_window(window), box)
        let popover = gtk_popover_new()!
        gtk_widget_set_parent(popover, box)
        let watch = FinalizationWatch(popover)
        let problems = NoNewProblems()
        // As GTK emits it when the popover hides; `g_signal_emit` itself is
        // variadic, which Swift cannot call.
        var instance = GValue()
        g_value_init(&instance, gtk_popover_get_type())
        g_value_set_object(&instance, UnsafeMutableRawPointer(popover))
        g_signal_emitv(&instance, g_signal_lookup("closed", gtk_popover_get_type()), 0, nil)
        g_value_unset(&instance)
        gtk_widget_unparent(popover)
        #expect(watch.isFinalized, "nothing of the repair keeps the popover alive past its window")
        drainMainLoop()
        problems.check()
        gtk_window_destroy(terminal_gtk_window(window))
        drainMainLoop()
    }

    /// The launch itself, in a process of its own: this one's other tests
    /// may already have made a popover, which would hide a lookup made too
    /// early. A critical aborts the child, so it fails the test.
    @Test func installInAFreshProcessLogsNoCritical() async {
        await #expect(processExitsWith: .success) {
            await MainActor.run {
                guard gtk_init_check() != 0 else { exit(2) }
                // Nothing has made a popover yet, as at launch.
                guard g_type_class_peek(gtk_popover_get_type()) == nil else { exit(3) }
                g_log_set_always_fatal(GLogLevelFlags(rawValue: G_LOG_LEVEL_CRITICAL.rawValue))
                FocusRepairs.install()
                exit(FocusRepairs.installedHooks == 2 ? 0 : 4)
            }
        }
    }
}
