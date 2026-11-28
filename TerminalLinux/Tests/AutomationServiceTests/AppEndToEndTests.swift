//
//  AppEndToEndTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import GtkTestSupport
import TerminalCore
import Testing

@testable import AutomationService

/// The real app, driven only through the `terminal` command: it is started
/// on a nested X server of the caller's choosing with throwaway `XDG_*`
/// directories and a private session bus (`dbus-run-session`) — the
/// isolation `terminal-linux-check --shell-check` gives itself — armed with
/// `TERMINAL_AUTOMATION=1`, so its driver bridge lands in that throwaway
/// runtime directory and nowhere else.
///
/// Opt-in, because it needs a display and an app with the service wired in:
///
///     Xvfb :85 -screen 0 1800x1200x24 -nolisten tcp &
///     TERMINAL_E2E_APP=.build/debug/terminal-linux TERMINAL_E2E_DISPLAY=:85 \
///         swift test --filter AppEndToEndTests
///
/// Skipped unless both are set; refuses any display that is not an Xvfb or
/// Xephyr of this user's, so it never opens a window on a desktop.
extension LiveProcesses {
@Suite(.serialized, .enabled(if: AppRun.configuration != nil, "set TERMINAL_E2E_APP and TERMINAL_E2E_DISPLAY"))
struct AppEndToEndTests {
    @Test func theRealAppAnswersTheCommand() async throws {
        let (app, display) = try #require(AppRun.configuration)
        let temporary = TemporaryPaths()
        let home = temporary.root.appendingPathComponent("home")
        let work = temporary.root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let outside = CommandRun.outside(temporary, home: home)

        let process = try AppRun.launch(app, display: display, environment: outside, directory: work)
        defer {
            AppRun.quit(process, app: app)
            AppRun.sweep(root: temporary.root)
        }

        // The bridge appears once the shell has started the service.
        let directory = AutomationRuntimeDirectory.location(paths: temporary.paths)
        var bridge: AutomationBridge?
        for _ in 0..<200 where bridge == nil {
            if case .success(let found) = AutomationBridge.discover(environment: outside) { bridge = found }
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(bridge != nil, "no automation bridge in \(directory.url.path)")

        let opened = try await CommandRun.run([], environment: outside, directory: work)
        #expect(opened.status == 0, "\(opened.stderr)")

        // Run from the build, with no desktop entry anywhere: the window
        // carries the app's icon itself (`AppIcon`), which is what a dock
        // shows for a window it can match to no launcher entry.
        var iconed = false
        for _ in 0..<50 where !iconed {
            iconed = AppRun.mappedWindows(display: display).contains { AppRun.iconCount(ofWindow: $0, display: display) > 0 }
            if !iconed { try await Task.sleep(for: .milliseconds(100)) }
        }
        #expect(iconed, "no window of the app carries _NET_WM_ICON")

        let state = try await CommandRun.json(["+automation", "queryState"], environment: outside)
        let project = try #require(state["projects"]?.arrayValue?.last)
        let pane = try #require(project["tabs"]?.arrayValue?.first?["panes"]?.arrayValue?.first)
        let paneID = try #require(pane["pane_id"]?.stringValue)
        #expect(pane["terminal"]?["launch"]?["directory"]?.stringValue == work.path)
        // The window's own first terminal starts in the home the app was
        // given. Foundation's home on Linux is the password database's,
        // whatever `HOME` says, and that terminal once started in the real
        // home of whoever ran the test.
        let first = try #require(state["projects"]?.arrayValue?.first?["tabs"]?.arrayValue?.first?["panes"]?.arrayValue?.first)
        #expect(first["terminal"]?["cwd"]?.stringValue == home.path)

        let listed = try await CommandRun.json(["+pane", "list"], environment: outside)
        #expect(listed.arrayValue?.contains { $0["pane_id"]?.stringValue == paneID } == true)

        _ = try await CommandRun.json(
            ["+pane", "run", "--pane", paneID, "--", "sh", "-c", "echo cli-$((40+2))"], environment: outside
        )
        let waited = try await CommandRun.json(
            ["+pane", "wait-output", "--pane", paneID, "--contains", "cli-42", "--timeout", "20000"],
            environment: outside
        )
        #expect(waited["text"]?.stringValue?.contains("cli-42") == true)
        let read = try await CommandRun.json(["+pane", "read", "--pane", paneID, "--lines", "10"], environment: outside)
        #expect(read["text"]?.stringValue?.contains("cli-42") == true)

        let split = try await CommandRun.json(["+pane", "split", "--pane", paneID, "--right"], environment: outside)
        let newPane = try #require(split["pane_id"]?.stringValue)
        _ = try await CommandRun.json(
            ["+pane", "send", "--pane", newPane, "--text", "echo sent-$((6*7))", "--enter"], environment: outside
        )
        let echoed = try await CommandRun.json(
            ["+pane", "wait-output", "--pane", newPane, "--contains", "sent-42", "--timeout", "20000"],
            environment: outside
        )
        #expect(echoed["text"]?.stringValue?.contains("sent-42") == true)

        // From inside a real pane: its own environment and `terminal` on
        // PATH. The split pane, not the first: the command opened that one
        // with this caller's `PATH`, which has no `terminal`.
        let current = temporary.root.appendingPathComponent("current.json")
        _ = try await CommandRun.json(
            ["+pane", "run", "--pane", newPane, "--", "sh", "-c",
             "terminal +pane current > \(current.path) && echo inside-$((1+1))"],
            environment: outside
        )
        _ = try await CommandRun.json(
            ["+pane", "wait-output", "--pane", newPane, "--contains", "inside-2", "--timeout", "20000"],
            environment: outside
        )
        let inside = try JSONDecoder().decode(KeroJSONValue.self, from: Data(contentsOf: current))
        #expect(inside["pane_id"]?.stringValue == newPane)
        #expect(inside["is_caller"]?.boolValue == true)

        let after = try await CommandRun.json(["+automation", "queryState"], environment: outside)
        let tab = try #require(after["projects"]?.arrayValue?.last?["tabs"]?.arrayValue?.first)
        #expect(tab["layout"]?["split"]?["axis"]?.stringValue == "horizontal")
        #expect(tab["panes"]?.arrayValue?.count == 2)

        if let shots = ProcessInfo.processInfo.environment["TERMINAL_E2E_SHOTS"] {
            AppRun.capture(display: display, to: shots)
        }
    }

    /// The real entry point as a user starts it, which the end-to-end check
    /// (`terminal-linux-check`, a non-unique application of its own) cannot
    /// stand in for: the app puts a window on the display; a second
    /// `terminal-linux <directory>` on the same session bus starts no second
    /// app — GApplication hands the directory to the running one over D-Bus
    /// and the second exits — and the running one opens it as a project in
    /// its window; and SIGTERM quits it, window and all.
    @Test func aSecondLaunchHandsItsDirectoryToTheRunningApp() async throws {
        let (app, display) = try #require(AppRun.configuration)
        let temporary = TemporaryPaths()
        let home = temporary.root.appendingPathComponent("home")
        let work = temporary.root.appendingPathComponent("work")
        let handed = temporary.root.appendingPathComponent("handed over")
        for directory in [home, work, handed] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let outside = CommandRun.outside(temporary, home: home)

        let process = try AppRun.launch(app, display: display, environment: outside, directory: work)
        var quitDone = false
        defer {
            if !quitDone { AppRun.quit(process, app: app) }
            AppRun.sweep(root: temporary.root)
        }

        var windows: [String] = []
        for _ in 0..<300 where windows.isEmpty {
            windows = AppRun.mappedWindows(display: display)
            if windows.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        }
        try #require(windows.count == 1, "the app's window on \(display): \(windows)")
        let pid = try #require(AppRun.appProcess(under: process, app: app), "the app under its private bus")
        let environment = try #require(AppRun.environment(of: pid))
        try #require(environment["DBUS_SESSION_BUS_ADDRESS"]?.contains(temporary.root.path) == true,
                     "the app is on its own bus: \(environment["DBUS_SESSION_BUS_ADDRESS"] ?? "none")")

        // A second launch, with the first one's environment — its display
        // and its bus — and a directory to open.
        let second = Process()
        second.executableURL = app
        second.arguments = [handed.path]
        second.environment = environment
        second.currentDirectoryURL = work
        second.standardInput = FileHandle.nullDevice
        let secondLog = temporary.root.appendingPathComponent("second.log")
        _ = FileManager.default.createFile(atPath: secondLog.path, contents: nil)
        let secondOutput = try FileHandle(forWritingTo: secondLog)
        second.standardOutput = secondOutput
        second.standardError = secondOutput
        try second.runWithDefaultSignals()
        let deadline = Date().addingTimeInterval(20)
        while second.isRunning, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        if second.isRunning { second.terminate() }
        second.waitUntilExit()
        #expect(second.terminationReason == .exit && second.terminationStatus == 0,
                "the second launch hands over and exits: \((try? String(contentsOf: secondLog, encoding: .utf8)) ?? "")")
        #expect(AppRun.appProcess(under: process, app: app) == pid, "the first app goes on running")

        // The bridge is up once the first app's shell has started the service.
        for _ in 0..<200 {
            if case .success = AutomationBridge.discover(environment: outside) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        var opened = false
        for _ in 0..<100 where !opened {
            let state = try await CommandRun.json(["+automation", "queryState"], environment: outside)
            opened = state["projects"]?.arrayValue?.contains { project in
                project["tabs"]?.arrayValue?.first?["panes"]?.arrayValue?.first?["terminal"]?["launch"]?["directory"]?
                    .stringValue == handed.path
            } == true
            if !opened { try await Task.sleep(for: .milliseconds(100)) }
        }
        #expect(opened, "the running app opens the directory the second launch was given")
        #expect(AppRun.mappedWindows(display: display) == windows, "in the window it has, not a second one")

        AppRun.quit(process, app: app)
        quitDone = true
        #expect(!process.isRunning, "SIGTERM quits the app, and its private bus goes with it")
        #expect(AppRun.mappedWindows(display: display).isEmpty, "and its window is gone")
    }

    /// The one toolkit option the app lets through to GApplication,
    /// `--gapplication-service`, as a D-Bus service file would start it:
    /// the app takes its name on the bus and opens no window of its own;
    /// a plain launch on the same bus then activates it over D-Bus — the
    /// launch exits, and the service opens its window.
    @Test func startedAsADBusServiceItWaitsForActivation() async throws {
        let (app, display) = try #require(AppRun.configuration)
        let temporary = TemporaryPaths()
        let home = temporary.root.appendingPathComponent("home")
        let work = temporary.root.appendingPathComponent("work")
        for directory in [home, work] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let outside = CommandRun.outside(temporary, home: home)
        let process = try AppRun.launch(
            app, display: display, environment: outside, directory: work, arguments: ["--gapplication-service"]
        )
        defer {
            AppRun.quit(process, app: app)
            AppRun.sweep(root: temporary.root)
        }

        var pid: Int32?
        for _ in 0..<100 where pid == nil {
            pid = AppRun.appProcess(under: process, app: app)
            if pid == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        let service = try #require(pid, "the service under its private bus")
        let environment = try #require(AppRun.environment(of: service))
        // Time for a window it should not open.
        try await Task.sleep(for: .seconds(2))
        #expect(process.isRunning && AppRun.mappedWindows(display: display).isEmpty, "a service waits, with no window")

        let launch = Process()
        launch.executableURL = app
        launch.environment = environment
        launch.currentDirectoryURL = work
        launch.standardInput = FileHandle.nullDevice
        let log = temporary.root.appendingPathComponent("activation.log")
        _ = FileManager.default.createFile(atPath: log.path, contents: nil)
        let output = try FileHandle(forWritingTo: log)
        launch.standardOutput = output
        launch.standardError = output
        try launch.runWithDefaultSignals()
        let deadline = Date().addingTimeInterval(20)
        while launch.isRunning, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        if launch.isRunning { launch.terminate() }
        launch.waitUntilExit()
        #expect(launch.terminationReason == .exit && launch.terminationStatus == 0,
                "the plain launch activates the service and exits: \((try? String(contentsOf: log, encoding: .utf8)) ?? "")")
        var windows: [String] = []
        for _ in 0..<300 where windows.isEmpty {
            windows = AppRun.mappedWindows(display: display)
            if windows.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        }
        #expect(windows.count == 1, "activated over D-Bus, the service opens its window: \(windows)")
        #expect(AppRun.appProcess(under: process, app: app) == service, "the service itself, not a second app")
    }
}
}

enum AppRun {
    /// The app and the nested display, when the caller named both and the
    /// display is one of this user's own Xvfb or Xephyr servers, never a
    /// desktop's (`GtkTestDisplay.privateDisplayRefusal`).
    nonisolated static let configuration: (URL, String)? = {
        let environment = ProcessInfo.processInfo.environment
        guard let app = environment["TERMINAL_E2E_APP"], FileManager.default.isExecutableFile(atPath: app),
              let display = environment["TERMINAL_E2E_DISPLAY"], GtkTestDisplay.privateDisplayRefusal(display) == nil
        else { return nil }
        return (URL(fileURLWithPath: app), display)
    }()

    static func launch(
        _ app: URL, display: String, environment: [String: String], directory: URL, arguments: [String] = []
    ) throws -> Process {
        var environment = environment
        environment["DISPLAY"] = display
        // The display's cookie, where its server asks for one: `xvfb-run`
        // starts Xvfb with an authority file and names it here.
        if let authority = ProcessInfo.processInfo.environment["XAUTHORITY"] {
            environment["XAUTHORITY"] = authority
        }
        environment["GDK_BACKEND"] = "x11"
        environment["LIBGL_ALWAYS_SOFTWARE"] = "1"
        // No shader cache: Mesa would keep one in `XDG_CACHE_HOME` here, but
        // in the user's real home where that is missing.
        environment["MESA_SHADER_CACHE_DISABLE"] = "true"
        environment["GTK_IM_MODULE"] = "gtk-im-context-simple"
        environment["GTK_A11Y"] = "none"
        environment["SHELL"] = "/bin/sh"
        // Nothing on the private bus that would outlive the app: no portal,
        // no gvfs, no accessibility bus.
        environment["GTK_USE_PORTAL"] = "0"
        environment["ADW_DISABLE_PORTAL"] = "1"
        environment["GIO_USE_VFS"] = "local"
        environment["NO_AT_BRIDGE"] = "1"
        environment[AutomationEnvironment.armed] = "1"
        // A bus with no service directories: nothing — portals, gvfs, the
        // keyring — is activated on it to outlive the app or mount a file
        // system in the throwaway directory. GTK does without them.
        let busConfig = directory.deletingLastPathComponent().appendingPathComponent("session-bus.conf")
        try """
            <!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
             "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
            <busconfig>
              <type>session</type>
              <listen>unix:tmpdir=\(directory.deletingLastPathComponent().path)</listen>
              <policy context="default">
                <allow send_destination="*" eavesdrop="true"/>
                <allow eavesdrop="true"/>
                <allow own="*"/>
              </policy>
            </busconfig>
            """.write(to: busConfig, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/dbus-run-session")
        process.arguments = ["--config-file=\(busConfig.path)", "--", app.path] + arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        // To a file, not the test's own output: anything the app leaves
        // running must not hold the test runner's pipe open.
        let log = directory.deletingLastPathComponent().appendingPathComponent("app.log")
        _ = FileManager.default.createFile(atPath: log.path, contents: nil)
        let handle = try FileHandle(forWritingTo: log)
        process.standardOutput = handle
        process.standardError = handle
        try process.runWithDefaultSignals()
        return process
    }

    /// The app quits on SIGTERM as its Quit command does, and its private
    /// bus goes when it has. Only the app is signalled: taking the bus
    /// first would end the app without its quit.
    static func quit(_ process: Process, app: URL) {
        let deadline = Date().addingTimeInterval(10)
        let appPath = app.resolvingSymlinksInPath().path
        for pid in children(of: process.processIdentifier)
        where (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe")) == appPath {
            kill(pid, SIGTERM)
        }
        while process.isRunning, Date() < deadline { usleep(50_000) }
        if process.isRunning { process.terminate() }
    }

    /// Ends whatever is still running with `root` in its environment — a
    /// service the private bus activated, a shell — and only that: `root`
    /// is this test's own fresh directory, so nothing else carries it.
    static func sweep(root: URL) {
        let marker = Data(root.path.utf8)
        let mine = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
        for name in mine {
            guard let pid = Int32(name), pid != getpid(),
                  let environment = FileManager.default.contents(atPath: "/proc/\(name)/environ"),
                  environment.range(of: marker) != nil
            else { continue }
            kill(pid, SIGKILL)
        }
        usleep(200_000)
        // A FUSE file system a killed service mounted under `root` stays
        // mounted, and dead, until unmounted by its mount point.
        let mounts = (try? String(contentsOfFile: "/proc/self/mounts", encoding: .utf8)) ?? ""
        for line in mounts.split(separator: "\n") {
            let fields = line.split(separator: " ")
            guard fields.count > 2, fields[1].hasPrefix(root.path + "/"), fields[2].hasPrefix("fuse") else { continue }
            let unmount = Process()
            unmount.executableURL = URL(fileURLWithPath: "/usr/bin/fusermount")
            unmount.arguments = ["-u", String(fields[1])]
            try? unmount.runWithDefaultSignals()
            unmount.waitUntilExit()
        }
    }

    /// The app under the private bus `process` runs, by its executable.
    static func appProcess(under process: Process, app: URL) -> Int32? {
        let appPath = app.resolvingSymlinksInPath().path
        return children(of: process.processIdentifier).first {
            (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\($0)/exe")) == appPath
        }
    }

    /// The environment `pid` was started with, from `/proc`: a second launch
    /// takes the first one's display and session bus from it.
    static func environment(of pid: Int32) -> [String: String]? {
        guard let data = FileManager.default.contents(atPath: "/proc/\(pid)/environ") else { return nil }
        var environment: [String: String] = [:]
        for entry in data.split(separator: 0) {
            let text = String(decoding: entry, as: UTF8.self)
            guard let equals = text.firstIndex(of: "=") else { continue }
            environment[String(text[..<equals])] = String(text[text.index(after: equals)...])
        }
        return environment
    }

    /// The app's windows `display` shows, by the X window class the app
    /// names itself with (`AppPaths.applicationID`) and mapped: read with
    /// `xwininfo`, only ever from the nested display the test was given.
    static func mappedWindows(display: String) -> [String] {
        let tree = xwininfo(display: display, ["-root", "-tree"])
        let ids = tree.split(separator: "\n").compactMap { line -> String? in
            guard line.contains("(\"com.github.tigercosmos.terminal\" ") else { return nil }
            return line.split(separator: " ").first.map(String.init)
        }
        return ids.filter { xwininfo(display: display, ["-id", $0]).contains("Map State: IsViewable") }
    }

    /// How many icons the window's `_NET_WM_ICON` holds, read with `xprop`
    /// (in the same package as `xwininfo`) from the nested display alone.
    static func iconCount(ofWindow window: String, display: String) -> Int {
        xtool("xprop", display: display, ["-id", window, "_NET_WM_ICON"])
            .components(separatedBy: "Icon (").count - 1
    }

    private static func xwininfo(display: String, _ arguments: [String]) -> String {
        xtool("xwininfo", display: display, arguments)
    }

    private static func xtool(_ name: String, display: String, _ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/\(name)")
        process.arguments = ["-display", display] + arguments
        var environment = ["PATH": "/usr/bin:/bin"]
        if let authority = ProcessInfo.processInfo.environment["XAUTHORITY"] { environment["XAUTHORITY"] = authority }
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.runWithDefaultSignals()) != nil else { return "" }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// Direct children of `pid`, from `/proc`.
    private static func children(of pid: Int32) -> [Int32] {
        guard let text = try? String(contentsOfFile: "/proc/\(pid)/task/\(pid)/children", encoding: .utf8) else {
            return []
        }
        return text.split(separator: " ").compactMap { Int32($0) }
    }

    /// The nested server's root window as an XWD dump, through `xwd` —
    /// only ever on `display`, never a desktop's.
    static func capture(display: String, to directory: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xwd")
        process.arguments = ["-display", display, "-root", "-silent", "-out", "\(directory)/app-e2e.xwd"]
        try? process.runWithDefaultSignals()
        process.waitUntilExit()
    }
}
