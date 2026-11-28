//
//  InfoPanelTests.swift
//  TerminalLinux
//

import CGtk
import Foundation
import Glibc
import GtkInterop
import GtkTestSupport
import ShellPanels
import Testing
import TerminalCore
import WorkspaceModel

@testable import PanelInfo

/// The panel over a fixture `/proc`, in an unshown window, driven through
/// its own entry points: what it lists, what its menus do, and that it reads
/// nothing while hidden.
@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
@MainActor
struct InfoPanelTests {
    /// What the panel asked of the rest of the app.
    final class Log {
        var copied: [String] = []
        var opened: [URL] = []
        var revealed: [String] = []
        var launched: [[String]] = []
        var toasts: [String] = []
        var signals: [(pid: pid_t, signal: Int32)] = []
    }

    private func makePanel(_ proc: FakeProc, shell: FollowedShell? = FollowedShell(pid: 100)) -> (InfoPanel, Log, UnsafeMutablePointer<GtkWidget>) {
        let log = Log()
        let services = PanelServices(workspace: Workspace())
        services.revealHandler = { log.revealed.append($0.path) }
        services.toastHandler = { log.toasts.append($0) }
        let panel = InfoPanel(services: services)
        panel.reader = proc.reader()
        var signaller = ProcessSignaller(table: proc.table, user: 1000)
        signaller.open = { _ in 40 }
        signaller.send = { _, signal in
            if signal != 0 { MainActor.assumeIsolated { log.signals.append((101, signal)) } }
            return 0
        }
        signaller.close = { _ in }
        panel.signaller = signaller
        panel.followedShell = { _ in shell }
        panel.copyText = { log.copied.append($0) }
        panel.openURL = { log.opened.append($0) }
        panel.launch = { log.launched.append($0); return true }
        panel.rereadDelay = 10
        panel.searchPath = nil
        let window = gtk_window_new()!
        gtk_window_set_child(terminal_gtk_window(window), panel.widget)
        drainMainLoop()
        return (panel, log, window)
    }

    private func location(shell: String = "/work/repo/src", root: String = "/work/repo") -> PanelLocation {
        PanelLocation(root: .local(root), source: .shell, shellDirectory: shell, projectID: UUID(), sessionID: UUID())
    }

    private func tree() throws -> FakeProc {
        let proc = try FakeProc()
        try proc.process(100, parent: 1, command: "bash", executable: "/usr/bin/bash", children: [101, 102])
        try proc.process(101, parent: 100, command: "sleep", executable: "/usr/bin/sleep", arguments: ["sleep", "300"])
        try proc.process(102, parent: 100, command: "evil\u{202E}txt.exe", arguments: ["evil\nname"])
        try proc.socket(100, fd: 3, inode: 779)
        try proc.socket(101, fd: 3, inode: 777)
        try proc.tcp([(777, 8080, "0A"), (779, 3000, "0A")])
        return proc
    }

    @Test func itListsTheShellsProcessesAndPorts() async throws {
        let proc = try tree()
        let (panel, _, window) = makePanel(proc)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        panel.follow(location())
        panel.setActive(true)
        await panel.settled()
        drainMainLoop()
        let shown = shownTexts(under: panel.widget)
        #expect(shown.contains("bash"))
        #expect(shown.contains("pid 100"))
        #expect(shown.contains("sleep") && shown.contains("101"))
        #expect(shown.contains("8080") && shown.contains("3000"))
        // The current directory shows while it differs from the project's.
        #expect(shown.contains("CURRENT DIRECTORY") && shown.contains("/work/repo/src"))
        #expect(shown.contains("PROJECT DIRECTORY (AUTO)") && shown.contains("/work/repo"))
        // A process's own name is drawn without its override character.
        #expect(!shown.contains { $0.contains("\u{202E}") })
        #expect(shown.contains("evil\u{FFFD}txt.exe"))
        #expect(!shown.contains("No running processes"))
    }

    @Test func theCurrentDirectoryHidesAtTheProjectDirectory() async throws {
        let proc = try tree()
        let (panel, _, window) = makePanel(proc)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        panel.follow(location(shell: "/work/repo", root: "/work/repo"))
        panel.setActive(true)
        await panel.settled()
        let shown = shownTexts(under: panel.widget)
        #expect(!shown.contains("CURRENT DIRECTORY"))
        #expect(shown.contains("PROJECT DIRECTORY (AUTO)"))
    }

    @Test func nothingIsReadWhileHidden() async throws {
        let proc = try tree()
        let (panel, _, window) = makePanel(proc)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        panel.follow(location())
        panel.refresh(.periodic)
        await panel.settled()
        #expect(panel.readCount == 0)
        panel.setActive(true)
        await panel.settled()
        #expect(panel.readCount == 1)
        panel.setActive(false)
        panel.refresh(.periodic)
        panel.refresh(.commandFinished)
        await panel.settled()
        #expect(panel.readCount == 1)
    }

    /// A tick of the timer while a read runs is dropped, not queued behind
    /// it — a read slower than the interval would otherwise be followed by
    /// another at once, for ever; anything else asked for meanwhile is read
    /// once more.
    @Test func aPeriodicRefreshDuringAReadIsNotQueued() async throws {
        let proc = try tree()
        let (panel, _, window) = makePanel(proc)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        panel.follow(location())
        panel.setActive(true)
        #expect(panel.readCount == 1)
        panel.refresh(.periodic)
        panel.refresh(.periodic)
        await panel.settled()
        #expect(panel.readCount == 1)
        panel.refresh(.periodic)
        panel.refresh(.commandFinished)
        await panel.settled()
        #expect(panel.readCount == 3)
    }

    /// A tree cut short says so under each list.
    @Test func aListCutShortSaysSo() async throws {
        let proc = try tree()
        for fd in 4..<20 { try proc.socket(101, fd: fd, inode: UInt64(900 + fd)) }
        let (panel, _, window) = makePanel(proc)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        panel.follow(location())
        panel.setActive(true)
        await panel.settled()
        drainMainLoop()
        #expect(gtk_widget_get_visible(panel.moreProcesses) == 0 && gtk_widget_get_visible(panel.morePorts) == 0)

        panel.reader.processLimit = 1
        panel.reader.descriptorBudget = 3
        panel.refresh(.requested)
        await panel.settled()
        drainMainLoop()
        #expect(panel.snapshot.processes.count == 1)
        #expect(gtk_widget_get_visible(panel.moreProcesses) != 0 && gtk_widget_get_visible(panel.morePorts) != 0)
        let shown = shownTexts(under: panel.widget)
        #expect(shown.contains("More processes are running than are listed."))
        #expect(shown.contains("Not every descriptor was read, so some ports may be missing."))
    }

    /// The machine's TCP tables cut short: no "No listening ports", but the
    /// note that some may be missing — every descriptor was read, so it
    /// says the connections were not.
    @Test func aTCPTableCutShortSaysSo() async throws {
        let proc = try tree()
        try proc.tcp([(777, 8080, "0A"), (779, 3000, "0A")])
        let (panel, _, window) = makePanel(proc)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        // Not even the header's line whole.
        panel.reader.tableLimit = 40
        panel.follow(location())
        panel.setActive(true)
        await panel.settled()
        drainMainLoop()
        #expect(panel.snapshot.ports.isEmpty && !panel.snapshot.readEveryConnection)
        #expect(gtk_widget_get_visible(panel.noPorts) == 0 && gtk_widget_get_visible(panel.morePorts) != 0)
        let shown = shownTexts(under: panel.widget)
        #expect(shown.contains("Not every connection on this machine was read, so some ports may be missing."))
        #expect(!shown.contains("No listening ports"))
    }

    /// A read of shell A still running when the panel moves to another
    /// pane's shell B that was handed A's PID: A's processes are never
    /// shown for B — the read is dropped, and B's own read follows.
    @Test func aReadOfTheShellBeforeIsNotShownForTheNext() async throws {
        let proc = try tree()
        let (panel, _, window) = makePanel(proc)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let gate = ReadGate()
        panel.readFinished = { gate.hold() }
        panel.follow(location())
        panel.setActive(true)
        // A's read is done and held off the main actor.
        #expect(await waitUntil { gate.arrivals == 1 })
        // A exits; B, another pane's shell, has PID 100 now and runs only
        // the second process.
        try proc.process(100, parent: 1, command: "zsh", start: 500, children: [102])
        panel.follow(location())
        gate.release()
        // A's read lands on the main actor; B's starts once it has, and is
        // held in turn.
        #expect(await waitUntil { gate.arrivals == 2 })
        #expect(panel.readCount == 2)
        #expect(panel.snapshot == .empty, "A's read was dropped (\(panel.snapshot.processes.map(\.pid)))")
        gate.release()
        await panel.settled()
        #expect(panel.snapshot.shellStart == 500 && panel.snapshot.processes.map(\.pid) == [102])
    }

    /// Where a read waits once it is done, until the test lets it go — for
    /// 20 seconds at most, so a failure is a failure and not a hung run.
    private final class ReadGate: @unchecked Sendable {
        private let lock = NSLock()
        private let proceed = DispatchSemaphore(value: 0)
        private var count = 0

        /// How many reads have reached the gate.
        var arrivals: Int { lock.withLock { count } }

        func hold() {
            lock.withLock { count += 1 }
            _ = proceed.wait(timeout: .now() + 20)
        }

        func release() { proceed.signal() }
    }

    /// The followed shell's PID taken by another process — the shell
    /// exited and the session has not noticed yet: what runs under that
    /// process is not listed as the shell's.
    @Test func aShellWhosePIDWasReusedListsNothing() async throws {
        let proc = try tree()
        let (panel, _, window) = makePanel(proc)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        panel.follow(location())
        panel.setActive(true)
        await panel.settled()
        #expect(panel.snapshot.processes.map(\.pid) == [101, 102])
        try proc.process(100, parent: 1, command: "other", start: 900, children: [101])
        panel.refresh(.requested)
        await panel.settled()
        #expect(panel.snapshot == .empty)
    }

    /// The pane gone: no shell to read under, and nothing listed.
    @Test func aPaneThatWentAwayListsNothing() async throws {
        let proc = try tree()
        let (panel, _, window) = makePanel(proc, shell: nil)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        panel.follow(location())
        panel.setActive(true)
        await panel.settled()
        #expect(panel.readCount == 0)
        #expect(panel.snapshot == .empty)
        let shown = shownTexts(under: panel.widget)
        #expect(shown.contains("No running processes") && shown.contains("No listening ports"))
        #expect(shown.contains("Session"))
    }

    @Test func theMenusCopyOpenAndSignal() async throws {
        let proc = try tree()
        let (panel, log, window) = makePanel(proc)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        panel.follow(location())
        panel.setActive(true)
        await panel.settled()
        let sleep = try #require(panel.snapshot.processes.first { $0.pid == 101 })
        let port = try #require(panel.snapshot.ports.first { $0.port == 8080 })
        let shellPort = try #require(panel.snapshot.ports.first { $0.port == 3000 })

        panel.prepareMenu(for: .process(sleep))
        #expect(panel.actions.activate("copy-pid"))
        #expect(panel.actions.activate("copy-executable"))
        #expect(log.copied == ["101", "/usr/bin/sleep"])
        #expect(panel.actions.activate("terminate"))
        #expect(panel.actions.activate("force-kill"))
        #expect(log.signals.map(\.signal) == [SIGTERM, SIGKILL])

        panel.prepareMenu(for: .port(port))
        #expect(panel.actions.activate("copy-url"))
        #expect(panel.actions.activate("open-port"))
        #expect(log.copied.last == "http://localhost:8080")
        #expect(log.opened == [URL(string: "http://localhost:8080/")!])
        #expect(panel.actions.activate("kill-port"))
        #expect(log.signals.map(\.signal) == [SIGTERM, SIGKILL, SIGTERM])

        // The shell's own port has no Kill.
        panel.prepareMenu(for: .port(shellPort))
        #expect(!panel.actions.isEnabled("kill-port"))
        #expect(!panel.actions.activate("kill-port"))

        panel.prepareMenu(for: .directory("/work/repo"))
        #expect(panel.actions.activate("copy-path"))
        #expect(log.copied.last == "/work/repo")
        #expect(!panel.actions.isEnabled("terminate"))
    }

    /// A process names itself: an underscore in the name is drawn in the
    /// port's menu, not read as a mnemonic whose letter would choose Kill
    /// Process while the menu is open.
    @Test func aPortsProcessNameMarksNoMnemonic() async throws {
        let proc = try tree()
        try proc.process(102, parent: 100, command: "chrome_crashpad")
        try proc.socket(102, fd: 3, inode: 790)
        try proc.tcp([(777, 8080, "0A"), (779, 3000, "0A"), (790, 9222, "0A")])
        let (panel, _, window) = makePanel(proc)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        panel.follow(location())
        panel.setActive(true)
        await panel.settled()
        let port = try #require(panel.snapshot.ports.first { $0.port == 9222 })
        #expect(port.processName == "chrome_crashpad")
        // The labels of the menu GTK is handed, where the escaping happens.
        var labels: [String] = []
        func collect(_ model: UnsafeMutablePointer<GMenuModel>) {
            for index in 0..<g_menu_model_get_n_items(model) {
                if let label = terminal_menu_item_dup_string(model, index, "label") {
                    labels.append(String(cString: label))
                    g_free(label)
                }
                for link in ["section", "submenu"] {
                    guard let child = g_menu_model_get_item_link(model, index, link) else { continue }
                    collect(child)
                    g_object_unref(child)
                }
            }
        }
        let menu = Menus.make(panel.menuItems(for: .port(port)))
        defer { g_object_unref(UnsafeMutableRawPointer(menu)) }
        collect(terminal_g_menu_model(UnsafeMutableRawPointer(menu)))
        #expect(labels.contains("Kill Process (chrome__crashpad)"))
        #expect(!labels.contains { $0.contains("chrome_crashpad") })
    }

    /// A process that is not the user's own lists without Terminate.
    @Test func anotherUsersProcessCannotBeSignalled() async throws {
        let proc = try tree()
        try proc.process(102, parent: 100, command: "sudo", uid: 0)
        let (panel, log, window) = makePanel(proc)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        panel.follow(location())
        panel.setActive(true)
        await panel.settled()
        let sudo = try #require(panel.snapshot.processes.first { $0.pid == 102 })
        panel.prepareMenu(for: .process(sudo))
        #expect(!panel.actions.isEnabled("terminate"))
        #expect(!panel.actions.isEnabled("force-kill"))
        #expect(panel.actions.isEnabled("copy-pid"))
        panel.signal(sudo, force: true)
        #expect(log.signals.isEmpty)
    }

    /// Terminate, then the list again: the row goes once the process has.
    @Test func aTerminatedProcessLeavesTheList() async throws {
        let proc = try tree()
        let (panel, _, window) = makePanel(proc)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        panel.follow(location())
        panel.setActive(true)
        await panel.settled()
        let sleep = try #require(panel.snapshot.processes.first { $0.pid == 101 })
        try proc.write("100/task/100/children", "102")
        panel.signal(sleep, force: false)
        #expect(await waitUntil { !panel.snapshot.processes.contains { $0.pid == 101 } })
        #expect(!shownTexts(under: panel.widget).contains("sleep"))
    }

    @Test func theDirectoryButtonsRevealLaunchAndCopy() async throws {
        let proc = try tree()
        let (panel, log, window) = makePanel(proc)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        try proc.write("bin/code", "#!/bin/sh\n")
        chmod(proc.root + "/bin/code", 0o755)
        panel.searchPath = proc.root + "/bin"
        panel.follow(location())
        panel.setActive(true)
        await panel.settled()
        #expect(gtk_widget_get_visible(panel.projectGroup.editorButton) != 0)
        terminal_button_emit_clicked(terminal_gtk_button(panel.projectGroup.revealButton))
        terminal_button_emit_clicked(terminal_gtk_button(panel.projectGroup.editorButton))
        terminal_button_emit_clicked(terminal_gtk_button(panel.projectGroup.copyButton))
        drainMainLoop()
        #expect(log.revealed == ["/work/repo"])
        #expect(log.launched == [[proc.root + "/bin/code", "/work/repo"]])
        #expect(log.copied == ["/work/repo"])

        // No `code` on PATH: no button.
        panel.setActive(false)
        panel.searchPath = "/nonexistent"
        panel.setActive(true)
        await panel.settled()
        #expect(gtk_widget_get_visible(panel.projectGroup.editorButton) == 0)
    }

    @Test func aTerminalInsideSSHSaysSo() async throws {
        let proc = try tree()
        let (panel, _, window) = makePanel(proc, shell: FollowedShell(pid: 100, remoteHost: "devbox"))
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        panel.follow(location())
        panel.setActive(true)
        await panel.settled()
        let shown = shownTexts(under: panel.widget)
        #expect(shown.contains("This terminal is connected to devbox. The processes and ports below are on this machine."))
        #expect(shown.contains("sleep"))
    }
}
