//
//  AppOptionsTests.swift
//  TerminalLinux
//

import Testing

@testable import TerminalApp

/// The app's command line: its own flags, the directories to open, and
/// everything else — a check's flag among them, since the checks are a
/// program of their own (`terminal-linux-check`) — refused, never taken for
/// a directory to open.
struct AppOptionsTests {
    @Test func theAppsOwnFlags() {
        let options = AppOptions(["terminal-linux", "--quit-after", "2.5", "--print-resources", "work"])
        #expect(options.quitAfter == 2.5 && options.printResources && options.directories == ["work"])
        #expect(options.unknownFlags.isEmpty)
        #expect(AppOptions(["terminal-linux", "--install-desktop-entry"]).installDesktopEntry)
        #expect(AppOptions(["terminal-linux", "--uninstall-desktop-entry"]).uninstallDesktopEntry)
    }

    @Test func aChecksFlagIsUnknownToTheApp() {
        let options = AppOptions([
            "terminal-linux", "--shell-check", "--nested-display", ":9", "--shots-dir", "shots",
        ])
        #expect(options.unknownFlags == ["--shell-check", "--nested-display", "--shots-dir"])
        // What follows an unknown flag is no value of the app's.
        #expect(options.directories == [":9", "shots"])
    }

    /// `--quit-after` takes a number of seconds the timer can wait — finite,
    /// from 0 to a day — and never a flag: a negative, infinite or NaN
    /// value would trap where it becomes milliseconds, and a flag taken for
    /// the number would be lost.
    @Test func quitAfterTakesOnlyANumberOfSecondsItCanWait() {
        for bad in ["-1", "inf", "nan", "-inf", "1e300", "86401", "two"] {
            let options = AppOptions(["terminal-linux", "--quit-after", bad])
            #expect(options.quitAfter == nil && options.invalidValues == ["--quit-after"], "\(bad)")
            #expect(options.refusal != nil, "\(bad) is refused")
        }
        for good in ["0", "0.5", "86400"] {
            let options = AppOptions(["terminal-linux", "--quit-after", good])
            #expect(options.quitAfter == Double(good) && options.refusal == nil, "\(good)")
        }
        // The flag after a missing number is still a flag.
        let swallowed = AppOptions(["terminal-linux", "--quit-after", "--print-resources"])
        #expect(swallowed.printResources && swallowed.quitAfter == nil && swallowed.invalidValues == ["--quit-after"])
        #expect(swallowed.directories.isEmpty)
        // A negative number is no value, and is not taken for a directory.
        let negative = AppOptions(["terminal-linux", "--quit-after", "-1"])
        #expect(negative.directories.isEmpty && negative.unknownFlags == ["-1"])
        #expect(negative.refusal == AppText.needsSeconds("--quit-after", maximum: 86_400))
        // At the end of the line.
        #expect(AppOptions(["terminal-linux", "--quit-after"]).invalidValues == ["--quit-after"])
    }

    @Test func aValueIsNeverAFlag() {
        let arguments = ["x", "--quit-after", "--shots-dir", "dir", "-"]
        #expect(AppOptions.value(at: 2, in: arguments) == nil)
        #expect(AppOptions.value(at: 3, in: arguments) == "dir")
        #expect(AppOptions.value(at: 4, in: arguments) == nil)
        #expect(AppOptions.value(at: 5, in: arguments) == nil)
    }

    /// GApplication's `--gapplication-service`, which a D-Bus service file
    /// starts the app with, goes through to GApplication; GTK 3's own
    /// options, which GTK 4 does not have, are refused as unknown.
    @Test func theToolkitsServiceFlagGoesThroughAndGTK3sOptionsAreRefused() {
        let service = AppOptions(["terminal-linux", "--gapplication-service"])
        #expect(service.toolkitFlags == ["--gapplication-service"] && service.refusal == nil)
        #expect(service.directories.isEmpty && service.unknownFlags.isEmpty)
        for flag in ["--display=:1", "--class", "--name", "--g-fatal-warnings", "--gapplication-app-id=x", "--help"] {
            let options = AppOptions(["terminal-linux", flag])
            #expect(options.unknownFlags == [flag] && options.toolkitFlags.isEmpty, "\(flag)")
            #expect(options.refusal == AppText.unknownOption(flag))
        }
    }

    @Test func afterADoubleDashEverythingIsADirectory() {
        let options = AppOptions(["terminal-linux", "--", "--shell-check", "-", "with space"])
        #expect(options.unknownFlags.isEmpty)
        #expect(options.directories == ["--shell-check", "-", "with space"])
        // A lone dash names a directory too.
        #expect(AppOptions(["terminal-linux", "-"]).directories == ["-"])
    }
}
