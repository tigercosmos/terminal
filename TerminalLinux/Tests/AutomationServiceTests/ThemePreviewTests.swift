//
//  ThemePreviewTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import Testing
import WorkspaceModel

@testable import AutomationService

/// What the app's `Appearance` would do, recorded: the names it offers are
/// `ThemeNames`'s, as the settings piece's are.
final class ThemeControlLog {
    enum Call: Equatable {
        case preview(String, dark: Bool)
        case save(String, dark: Bool)
        case restore
    }

    private(set) var calls: [Call] = []

    var control: AutomationThemeControl {
        AutomationThemeControl(
            preview: { [self] name, dark in
                guard ThemeNames.isCommonTheme(named: name, dark: dark) else { return false }
                calls.append(.preview(name, dark: dark))
                return true
            },
            save: { [self] name, dark in
                guard ThemeNames.isCommonTheme(named: name, dark: dark) else { return false }
                calls.append(.save(name, dark: dark))
                return true
            },
            restore: { [self] in calls.append(.restore) }
        )
    }
}

/// `theme.preview`, `theme.save` and `theme.cancel`: who may send them,
/// what they check, and that a preview never outlives the command that
/// started it.
extension LiveProcesses {
@Suite(.serialized)
struct ThemePreviewTests {
    private func launchRequest(
        _ fixture: ServiceFixture, _ method: String, _ params: [String: KeroJSONValue]
    ) -> KeroAutomationRequest {
        let session = fixture.workspace.projects.first?.sessions.first ?? fixture.workspace.newProject().sessions[0]
        let token = fixture.environment(of: session)[AutomationEnvironment.cliToken] ?? ""
        return KeroAutomationRequest(version: 1, id: UUID().uuidString, method: method, token: token, terminalID: "", params: params)
    }

    private func preview(_ id: String, _ theme: String, dark: Bool = true, pid: Int32 = getpid()) -> [String: KeroJSONValue] {
        ["id": .string(id), "pid": .number(Double(pid)), "appearance": .string(dark ? "dark" : "light"), "theme": .string(theme)]
    }

    /// This test process, as the socket names it for a request it sends.
    /// The test process is running, so its own stat is there to read.
    private var me: AutomationProcessIdentity { AutomationProcessIdentity.current(pid: getpid())! }

    @Test func theLaunchSecretPreviewsSavesAndCancels() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let router = fixture.service.router
        let log = ThemeControlLog()

        // Without the app's control, nothing to drive.
        let early = await router.route(launchRequest(fixture, "theme.preview", preview("a", "Nord")), peer: me)
        #expect(early.error?.code == "not_available")
        router.themePreviews.control = log.control

        let shown = await router.route(launchRequest(fixture, "theme.preview", preview("a", "Nord")), peer: me)
        #expect(shown.ok)
        #expect(shown.result?.objectValue?["theme"]?.stringValue == "Nord")
        #expect(router.themePreviews.owner?.id == "a" && router.themePreviews.owner?.process == me)
        let light = await router.route(launchRequest(fixture, "theme.preview", preview("a", "GitHub", dark: false)), peer: me)
        #expect(light.ok)

        // A cancel from someone else's invocation restores nothing.
        let stranger = await router.route(launchRequest(fixture, "theme.cancel", ["id": .string("b")]), peer: me)
        #expect(stranger.result?.objectValue?["restored"]?.boolValue == false)
        let cancelled = await router.route(launchRequest(fixture, "theme.cancel", ["id": .string("a")]), peer: me)
        #expect(cancelled.result?.objectValue?["restored"]?.boolValue == true)
        #expect(router.themePreviews.owner == nil)
        #expect(log.calls == [.preview("Nord", dark: true), .preview("GitHub", dark: false), .restore])

        // Save: the owner's, once; then the preview is over.
        _ = await router.route(launchRequest(fixture, "theme.preview", preview("c", "Dracula")), peer: me)
        let replaced = await router.route(launchRequest(fixture, "theme.save", [
            "id": .string("d"), "appearance": .string("dark"), "theme": .string("Nord"),
        ]), peer: me)
        #expect(replaced.error?.code == "preview_replaced")
        let saved = await router.route(launchRequest(fixture, "theme.save", [
            "id": .string("c"), "appearance": .string("dark"), "theme": .string("Dracula"),
        ]), peer: me)
        #expect(saved.ok)
        #expect(router.themePreviews.owner == nil)
        #expect(log.calls.suffix(2) == [.preview("Dracula", dark: true), .save("Dracula", dark: true)])
        let late = await router.route(launchRequest(fixture, "theme.cancel", ["id": .string("c")]), peer: me)
        #expect(late.result?.objectValue?["restored"]?.boolValue == false)
        #expect(log.calls.last == .save("Dracula", dark: true))
    }

    @Test func badRequestsChangeNothing() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let router = fixture.service.router
        let log = ThemeControlLog()
        router.themePreviews.control = log.control

        for params in [
            preview("", "Nord"),
            preview("a", ""),
            ["id": .string("a"), "appearance": .string("dim"), "theme": .string("Nord")],
            ["id": .string("a"), "theme": .string("Nord")],
            preview(String(repeating: "x", count: 129), "Nord"),
            preview("a", "Nord\u{1B}[2J"),
        ] {
            #expect(await router.route(launchRequest(fixture, "theme.preview", params), peer: me).error?.code == "invalid_params")
        }
        // A light name for dark, and a name nobody offers.
        #expect(await router.route(launchRequest(fixture, "theme.preview", preview("a", "GitHub")), peer: me).error?.code == "unknown_theme")
        #expect(await router.route(launchRequest(fixture, "theme.save", [
            "id": .string("a"), "appearance": .string("light"), "theme": .string("Nope"),
        ]), peer: me).error?.code == "unknown_theme")
        // A process that is not running cannot own a preview, nor can a
        // request whose sender is not known.
        #expect(await router.route(launchRequest(fixture, "theme.preview", preview("a", "Nord"))).error?.code == "process_not_found")
        router.themePreviews.processIsRunning = { _ in false }
        #expect(await router.route(launchRequest(fixture, "theme.preview", preview("a", "Nord")), peer: me).error?.code == "process_not_found")
        #expect(log.calls.isEmpty)
        #expect(router.themePreviews.owner == nil)

        // A pane's own capability is not the launch secret.
        let session = fixture.workspace.projects[0].sessions[0]
        let fromPane = await router.route(fixture.request("theme.preview", from: session, preview("a", "Nord")))
        #expect(fromPane.error?.code == "method_not_found")
    }

    /// The command was killed, or its pane closed under it: the next check
    /// finds its process gone and restores the saved themes, once.
    @Test func anAbandonedPreviewIsRestored() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let router = fixture.service.router
        let log = ThemeControlLog()
        router.themePreviews.control = log.control
        var running = true
        router.themePreviews.processIsRunning = { _ in running }

        #expect(await router.route(launchRequest(fixture, "theme.preview", preview("a", "Nord")), peer: me).ok)
        router.checkThemePreviewOwner()
        #expect(log.calls == [.preview("Nord", dark: true)])
        running = false
        router.checkThemePreviewOwner()
        router.checkThemePreviewOwner()
        #expect(log.calls == [.preview("Nord", dark: true), .restore])
        #expect(router.themePreviews.owner == nil)

        // At quit the preview is dropped, not restored: nothing was saved.
        running = true
        #expect(await router.route(launchRequest(fixture, "theme.preview", preview("b", "Nord")), peer: me).ok)
        running = false
        fixture.service.stop()
        router.checkThemePreviewOwner()
        #expect(log.calls.last == .preview("Nord", dark: true))
    }

    /// The real check, on a real process: killed, it is found gone within
    /// the monitor's interval — and so is one that exited unreaped, and a
    /// PID that now belongs to a process started at another time.
    @Test func theMonitorNoticesARealProcessExit() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let router = fixture.service.router
        let log = ThemeControlLog()
        router.themePreviews.control = log.control

        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.runWithDefaultSignals()
        let sleeping = try #require(AutomationProcessIdentity.current(pid: sleeper.processIdentifier))
        #expect(sleeping.isRunning)
        #expect(await router.route(launchRequest(fixture, "theme.preview", preview("a", "Nord")), peer: sleeping).ok)
        // SIGKILL, not `terminate()`: a test runner may hand its children
        // SIGTERM blocked.
        kill(sleeper.processIdentifier, SIGKILL)
        let deadline = Date().addingTimeInterval(5)
        while log.calls.last != .restore, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(log.calls == [.preview("Nord", dark: true), .restore])

        // A zombie — exited, not yet waited for — is gone too.
        var pid: pid_t = 0
        let arguments = [strdup("/bin/true"), nil]
        defer { arguments.forEach { free($0) } }
        try #require(ChildProcessSignals.posixSpawn(&pid, "/bin/true", arguments: arguments, environment: nil) == 0)
        let zombieDeadline = Date().addingTimeInterval(5)
        while AutomationProcessIdentity.current(pid: pid) != nil, Date() < zombieDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(kill(pid, 0) == 0, "still a zombie, unreaped: kill(2) alone would call it running")
        #expect(AutomationProcessIdentity.current(pid: pid) == nil)
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        #expect(AutomationProcessIdentity.current(pid: pid) == nil)
        #expect(AutomationProcessIdentity.current(pid: 1) == nil)

        // The same PID, started at another time: another process, which
        // kill(2) would have taken for the one that previewed.
        #expect(me.isRunning)
        #expect(!AutomationProcessIdentity(pid: me.pid, startTime: try #require(me.startTime) + 1).isRunning)
    }

    /// A peer whose `/proc/<pid>/stat` cannot be read — `hidepid`, another
    /// PID namespace — is known by its PID alone while the PID names a
    /// process, rather than not at all.
    @Test func aPeerWithAnUnreadableStatIsKnownByItsPID() throws {
        let unreadable = AutomationProcessIdentity.resolve(pid: 4242, stat: nil, exists: { true })
        #expect(unreadable == AutomationProcessIdentity(pid: 4242, startTime: nil))
        #expect(AutomationProcessIdentity.resolve(pid: 4242, stat: nil, exists: { false }) == nil, "and gone when no process has it")

        let read = AutomationProcessIdentity(pid: 4242, startTime: 7)
        let pidOnly = AutomationProcessIdentity(pid: 4242, startTime: nil)
        #expect(pidOnly.isSameProcess(as: pidOnly), "two unreadable identities with one PID are one owner")
        #expect(read.isSameProcess(as: pidOnly) && pidOnly.isSameProcess(as: read))
        #expect(!read.isSameProcess(as: AutomationProcessIdentity(pid: 4242, startTime: 8)), "known start times still tell two apart")
        #expect(!pidOnly.isSameProcess(as: AutomationProcessIdentity(pid: 4243, startTime: nil)))
        // This process, by its PID alone, runs.
        #expect(AutomationProcessIdentity(pid: getpid(), startTime: nil).isRunning)
    }

    /// The scenarios of the review: the save of a preview's owner, and the
    /// preview itself, when the start time of the process asking could not
    /// be read — at the preview, at the save, or both.
    @Test func anOwnerWhoseStartTimeCannotBeReadStillPreviewsAndSaves() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let router = fixture.service.router
        let log = ThemeControlLog()
        router.themePreviews.control = log.control
        let pidOnly = AutomationProcessIdentity(pid: me.pid, startTime: nil)

        // Unreadable at the preview, and at the save.
        #expect(await router.route(launchRequest(fixture, "theme.preview", preview("a", "Nord")), peer: pidOnly).ok)
        let saved = await router.route(launchRequest(fixture, "theme.save", [
            "id": .string("a"), "appearance": .string("dark"), "theme": .string("Nord"),
        ]), peer: pidOnly)
        #expect(saved.ok, "\(String(describing: saved.error))")

        // Read at the preview, unreadable at the cancel.
        #expect(await router.route(launchRequest(fixture, "theme.preview", preview("b", "Dracula")), peer: me).ok)
        let cancelled = await router.route(launchRequest(fixture, "theme.cancel", ["id": .string("b")]), peer: pidOnly)
        #expect(cancelled.result?.objectValue?["restored"]?.boolValue == true)

        // A start time that was read and differs is still another process.
        #expect(await router.route(launchRequest(fixture, "theme.preview", preview("c", "Nord")), peer: pidOnly).ok)
        let other = AutomationProcessIdentity(pid: me.pid, startTime: try #require(me.startTime) + 1)
        let ownerSaved = await router.route(launchRequest(fixture, "theme.save", [
            "id": .string("c"), "appearance": .string("dark"), "theme": .string("Nord"),
        ]), peer: me)
        #expect(ownerSaved.ok, "PID-only owner, a readable asker with that PID: the same process")
        #expect(await router.route(launchRequest(fixture, "theme.preview", preview("d", "Nord")), peer: me).ok)
        let stranger = await router.route(launchRequest(fixture, "theme.save", [
            "id": .string("d"), "appearance": .string("dark"), "theme": .string("Nord"),
        ]), peer: other)
        #expect(stranger.error?.code == "preview_replaced")
        #expect(log.calls == [
            .preview("Nord", dark: true), .save("Nord", dark: true), .preview("Dracula", dark: true), .restore,
            .preview("Nord", dark: true), .save("Nord", dark: true), .preview("Nord", dark: true),
        ])
    }

    /// Invocation A previews, then 65 other commands — each its own
    /// process — replace one another, and the last cancels: A's save is
    /// still refused, however many replaced it. A list of the replaced
    /// forgot A after 64.
    @Test func aReplacedInvocationStaysReplacedAfterManyOthers() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let router = fixture.service.router
        let log = ThemeControlLog()
        router.themePreviews.control = log.control
        var gone: Set<Int32> = []
        router.themePreviews.processIsRunning = { !gone.contains($0.pid) }
        func process(_ index: Int) -> AutomationProcessIdentity { AutomationProcessIdentity(pid: Int32(20_000 + index), startTime: 5) }

        #expect(await router.route(launchRequest(fixture, "theme.preview", preview("a", "Nord")), peer: process(0)).ok)
        for index in 1...65 {
            #expect(await router.route(launchRequest(fixture, "theme.preview", preview("b\(index)", "Dracula")), peer: process(index)).ok)
        }
        let cancelled = await router.route(launchRequest(fixture, "theme.cancel", ["id": .string("b65")]), peer: process(65))
        #expect(cancelled.result?.objectValue?["restored"]?.boolValue == true)
        let late = await router.route(launchRequest(fixture, "theme.save", [
            "id": .string("a"), "appearance": .string("dark"), "theme": .string("Nord"),
        ]), peer: process(0))
        #expect(late.error?.code == "preview_replaced")
        #expect(!log.calls.contains(.save("Nord", dark: true)))

        // What bounds the table: the invocations of processes that are
        // gone are dropped at the next preview, and they can save nothing.
        for index in 1...65 { gone.insert(process(index).pid) }
        #expect(await router.route(launchRequest(fixture, "theme.preview", preview("z", "Nord")), peer: process(99)).ok)
        #expect(Set(router.themePreviews.invocations.keys) == ["a", "z"])
        // One live process keeps its newest invocations only.
        for index in 0..<(AutomationThemePreviews.invocationsPerProcess + 10) {
            #expect(await router.route(launchRequest(fixture, "theme.preview", preview("y\(index)", "Nord")), peer: process(98)).ok)
        }
        #expect(router.themePreviews.invocations.values.filter { $0.process == process(98) }.count
            == AutomationThemePreviews.invocationsPerProcess)
        #expect(router.themePreviews.invocations["a"] != nil, "another process's are untouched")
    }

    /// `/proc/<pid>/stat` read from the last parenthesis, whatever the
    /// command called itself.
    @Test func theStartTimeIsTheTwentySecondField() {
        let tail = "S 1 9 8 0 -1 4194304 95 0 0 0 1 2 0 0 20 0 1 0 123456 8192 300"
        #expect(AutomationProcessIdentity.parse(stat: "77 (sleep) \(tail)", pid: 77)
            == AutomationProcessIdentity(pid: 77, startTime: 123456))
        #expect(AutomationProcessIdentity.parse(stat: "77 (a b) (c) d)) \(tail)", pid: 77)?.startTime == 123456)
        #expect(AutomationProcessIdentity.parse(stat: "77 (z) Z 1 9 8 0 -1 4194304 95 0 0 0 1 2 0 0 20 0 1 0 5 0 0", pid: 77) == nil,
                "a zombie is gone")
        #expect(AutomationProcessIdentity.parse(stat: "77 (sleep) S 1 9 8", pid: 77) == nil)
        #expect(AutomationProcessIdentity.parse(stat: "", pid: 77) == nil)
    }
}

/// `terminal +themes` itself, in a real shell on a real pseudo-terminal,
/// against the service with a recording control: the keys a user presses,
/// and what reaches the app.
@Suite(.serialized, .enabled(if: CommandRun.executable != nil, "build terminal-cli first"))
struct ThemeBrowserCommandTests {
    @Test func theBrowserPreviewsSavesCancelsAndNeverLeavesAPreview() async throws {
        let temporary = TemporaryPaths()
        let home = temporary.root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let workspace = Workspace()
        let factory = PTYSurfaceFactory(home: home.path, temporaryDirectory: temporary.root)
        workspace.surfaceFactory = factory
        let service = try AutomationService(
            workspace: workspace, paths: temporary.paths,
            configuration: AutomationService.Configuration(
                armed: false, commandExecutable: CommandRun.executable, inheritedPath: "/usr/bin:/bin"
            )
        )
        factory.cliEnvironment = service.cliEnvironment
        service.themeCatalog = { AutomationThemeCatalog(isDark: true, selectedDark: "Nord", selectedLight: "GitHub") }
        let log = ThemeControlLog()
        service.router.themePreviews.control = log.control
        defer {
            service.stop()
            workspace.terminateAll()
            factory.closeAll()
        }
        let command = try #require(CommandRun.executable).path

        func waitFor(_ what: String, _ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(10)
            while !condition() {
                guard Date() < deadline else {
                    Issue.record("timed out waiting for \(what); calls: \(log.calls)")
                    throw CancellationError()
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        func openPane() async throws -> PTYTerminalSurface {
            let session = workspace.newProject().sessions[0]
            let surface = try #require(factory.surfaces[session.id])
            try await waitFor("the prompt") { surface.text.contains("$ ") }
            return surface
        }

        // Arrows preview each theme they land on; Esc restores.
        let pane = try await openPane()
        pane.sendText("'\(command)' +themes --dark; echo status=$?\n")
        try await waitFor("the first preview") { log.calls == [.preview("Nord", dark: true)] }
        try await waitFor("the list") { pane.text.contains("Terminal +themes") }
        pane.sendText("\u{1B}[B")
        try await waitFor("the next theme") { log.calls.last == .preview("Nvim Dark", dark: true) }
        pane.sendText("\u{1B}OA")
        try await waitFor("back up") { log.calls.last == .preview("Nord", dark: true) }
        // Typing filters; the selection moves to the first match.
        pane.sendText("drac")
        try await waitFor("the filter") { log.calls.last == .preview("Dracula", dark: true) }
        pane.sendText("\u{1B}")
        try await waitFor("the cancel") { log.calls.last == .restore }
        try await waitFor("the exit") { pane.text.contains("status=0") }

        // Tab switches to the light list; Return saves.
        pane.sendText("'\(command)' +themes --dark; echo saved=$?\n")
        try await waitFor("the second browser") { log.calls.last == .preview("Nord", dark: true) }
        pane.sendText("\t")
        try await waitFor("the light list") { log.calls.last == .preview("GitHub", dark: false) }
        pane.sendText("\u{1B}[B\r")
        try await waitFor("the save") { log.calls.last == .save("GitHub Light High Contrast", dark: false) }
        try await waitFor("the saved line") { pane.text.contains("saved=0") }
        #expect(pane.text.contains("Saved GitHub Light High Contrast as Terminal's Light theme."))

        // Ctrl+C cancels too.
        pane.sendText("'\(command)' +themes --light; echo interrupted=$?\n")
        try await waitFor("the third browser") { log.calls.last == .preview("GitHub", dark: false) }
        pane.sendText("\u{03}")
        try await waitFor("the Ctrl+C cancel") { log.calls.last == .restore }
        try await waitFor("the third exit") { pane.text.contains("interrupted=0") }

        // The pane closes under it — a hangup and then a kill, as closing a
        // terminal does: the app restores the saved themes on its own.
        let doomed = try await openPane()
        doomed.sendText("'\(command)' +themes\n")
        try await waitFor("the doomed preview") { log.calls.last == .preview("Nord", dark: true) }
        let before = log.calls.count
        doomed.close()
        try await waitFor("the restore after the pane closed") { log.calls.count == before + 1 && log.calls.last == .restore }
        #expect(service.router.themePreviews.owner == nil)

        // Killed outright: the same.
        let killed = try await openPane()
        killed.sendText("'\(command)' +themes\n")
        try await waitFor("the killed preview") { log.calls.last == .preview("Nord", dark: true) }
        let owner = try #require(service.router.themePreviews.ownerPID)
        kill(owner, SIGKILL)
        try await waitFor("the restore after SIGKILL") { log.calls.last == .restore }

        // --list is unchanged: every dark name, in order, and nothing else.
        let outside = CommandRun.outside(temporary, home: home)
        let session = workspace.projects[0].sessions[0]
        var inside = outside
        for (key, value) in service.terminalEnvironment(for: session) where key.hasPrefix("TERMINAL_") {
            inside[key] = value
        }
        let listed = try await CommandRun.run(["+themes", "--list", "--dark"], environment: inside)
        #expect(listed.status == 0, "\(listed.stderr)")
        #expect(listed.stdout == ThemeNames.dark.map { $0 + "\n" }.joined())
        // Not a terminal: refused, with macOS's message.
        let piped = try await CommandRun.run(["+themes"], environment: inside)
        #expect(piped.status == 1)
        #expect(piped.stderr.contains("needs an interactive terminal"))
    }
}
}
