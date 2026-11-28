//
//  SharedTestSupportTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import CGtk
import Foundation
import GtkTestSupport
import TestScratch
import Testing

/// What `GtkTestSupport` gives every GTK test target besides opening GTK:
/// the opt-in directories, the timed spin, pictures and XTest input — none
/// of which may reach the desktop's display.
@Suite(.serialized)
struct SharedTestSupportTests {
    /// Only with a variable that names something, and never on `:0`.
    @Test func anOptInDirectoryNeedsItsVariableAndAPrivateDisplay() {
        let variable = "TERMINAL_TEST_SUPPORT_PROBE_\(getpid())"
        #expect(GtkTestDisplay.shotsDirectory(from: variable) == nil)
        setenv(variable, "", 1)
        #expect(GtkTestDisplay.shotsDirectory(from: variable) == nil)
        setenv(variable, "/tmp/pictures", 1)
        #expect(GtkTestDisplay.shotsDirectory(from: variable) == (GtkTestDisplay.namesPrivateDisplay ? "/tmp/pictures" : nil))
        unsetenv(variable)
    }

    /// Refused before anything is opened: the desktop's display however
    /// spelled, a screen of it, and any name that is not a local `:N`.
    @Test func xTestRefusesTheDesktopAndRemoteDisplays() {
        for name in [":0", ":00", ":0.1", ":00.1", "localhost:85", "unix:0", "", "85"] {
            #expect(XTestInput(display: name) == nil, "\(name) refused")
        }
    }

    // MARK: - Which display is private

    @Test func theDisplayNumberIsReadAsXlibReadsIt() {
        for (name, number) in [(":0", 0), (":00", 0), (":0.0", 0), (":00.1", 0), (":85", 85), (":85.0", 85)] {
            #expect(GtkTestDisplay.localDisplayNumber(name) == number, "\(name)")
        }
        for name in ["", ":", "85", "localhost:5", "unix:0", ":0.", ":.0", ":85.0.1", ":8a", ": 85", ":-1"] {
            #expect(GtkTestDisplay.localDisplayNumber(name) == nil, "\(name) is not a local :N")
        }
    }

    /// Display 0 in every spelling, and a name with a host, are refused
    /// before any lock is read.
    @Test func displayZeroAndRemoteNamesAreRefused() {
        for name in [":0", ":00", ":0.0", ":00.1"] {
            #expect(GtkTestDisplay.privateDisplayRefusal(name)?.contains("display 0") == true, "\(name)")
        }
        #expect(GtkTestDisplay.privateDisplayRefusal("localhost:5")?.contains("not a local display") == true)
    }

    /// A display with no server lock — a number nobody serves, or a desktop
    /// whose lock lives elsewhere — is refused.
    @Test func aDisplayWithNoLockIsRefused() {
        let locks = ScratchDirectory.make(prefix: "display-locks").path
        #expect(GtkTestDisplay.privateDisplayRefusal(":1", lockDirectory: locks)?.contains("no server lock") == true)
    }

    /// A lock held by anything but an Xvfb or Xephyr — a desktop's Xorg, or
    /// here this test process — is refused.
    @Test func aLockHeldByAnotherServerIsRefused() throws {
        let locks = ScratchDirectory.make(prefix: "display-locks").path
        try "\(getpid())\n".write(toFile: locks + "/.X5-lock", atomically: false, encoding: .utf8)
        #expect(GtkTestDisplay.privateDisplayRefusal(":5", lockDirectory: locks)?.contains("not Xvfb or Xephyr") == true)
    }

    /// An Xvfb of this user's, started for the display named, is accepted —
    /// and the same Xvfb named by another number is not.
    @Test func anXvfbOfThisUsersIsAccepted() throws {
        let root = ScratchDirectory.make(prefix: "display-locks").path
        let processes = root + "/proc"
        try FileManager.default.createDirectory(atPath: processes + "/4242", withIntermediateDirectories: true)
        try "Xvfb\n".write(toFile: processes + "/4242/comm", atomically: false, encoding: .utf8)
        try Data("Xvfb\0:5\0-screen\00\01800x1200x24\0".utf8).write(to: URL(fileURLWithPath: processes + "/4242/cmdline"))
        try "      4242\n".write(toFile: root + "/.X5-lock", atomically: false, encoding: .utf8)
        try "4242\n".write(toFile: root + "/.X6-lock", atomically: false, encoding: .utf8)
        #expect(GtkTestDisplay.privateDisplayRefusal(":5", lockDirectory: root, processRoot: processes) == nil)
        #expect(GtkTestDisplay.privateDisplayRefusal(":5.0", lockDirectory: root, processRoot: processes) == nil)
        #expect(GtkTestDisplay.privateDisplayRefusal(":6", lockDirectory: root, processRoot: processes)?
            .contains("not started for :6") == true)
    }

    /// The real thing: on a display an Xvfb or Xephyr serves — a run under
    /// the display script, or on a worker's own Xvfb — that display is
    /// accepted. Without one there is nothing to look at.
    @Test func theXvfbThisRunIsGivenIsAccepted() {
        guard let display = ProcessInfo.processInfo.environment["DISPLAY"],
              let number = GtkTestDisplay.localDisplayNumber(display), number != 0,
              let lock = try? String(contentsOfFile: "/tmp/.X\(number)-lock", encoding: .utf8),
              let server = try? String(contentsOfFile: "/proc/\(lock.trimmingCharacters(in: .whitespacesAndNewlines))/comm",
                                       encoding: .utf8),
              ["Xvfb", "Xephyr"].contains(server.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return }
        #expect(GtkTestDisplay.privateDisplayRefusal(display) == nil)
        #expect(GtkTestDisplay.namesPrivateDisplay)
    }

    @Test func spinRunsForTheTimeGiven() async {
        let started = Date()
        await spin(50)
        #expect(Date().timeIntervalSince(started) >= 0.05)
    }

    /// No picture of a widget that has no size and no window to draw it.
    @Test(.enabled("needs a display") { await TestDisplay.check() })
    func aWidgetWithNothingToDrawItMakesNoPicture() {
        let label = owned(gtk_label_new("unshown")!)
        defer { g_object_unref(label) }
        #expect(!WidgetSnapshot.savePNG(of: label, to: "/nonexistent/never.png"))
    }
}
