//
//  ShellCheck+Remote.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import CGtk
import CheckSupport
import Foundation
import GtkInterop
import PanelCompare
import PanelFiles
import PanelGit
import ShellDiff
import ShellEditor
import ShellPanels
import SurfacePointer
import TerminalApp
import TerminalCore
import WorkspaceModel

/// A private SSH server for the check, run as the current user on loopback.
///
/// This machine has no `sshd` to run unprivileged, so the check brings its
/// own: Python's `asyncssh`, when it is installed — the step is skipped,
/// not failed, where it is not. The client side is the real
/// `/usr/bin/ssh`, in the pane and behind the panels, so destination
/// detection, `BatchMode`, the control master and its socket are the real
/// thing. Everything lives in one directory under the check's: host key,
/// client key and `authorized_keys`, a client config passed with `-F` (so
/// ssh never reads the user's `~/.ssh/config`), its own known_hosts, no
/// agent, and `home/` — the login directory, so the "remote" host's files
/// are the check's own throwaway ones.
struct CheckSSHServer {
    let directory: String
    let pid: Int32
    let port: Int
    var config: String { "\(directory)/ssh_config" }
    var home: String { "\(directory)/home" }

    /// The server's source; see the type's comment.
    static let source = #"""
    import asyncio, fcntl, os, pty, signal, struct, subprocess, sys, termios
    import asyncssh

    directory, auth = sys.argv[1], sys.argv[2]
    # `banner`: commands run under a login shell whose startup file greets
    # on stdout, as a `zshenv` or `BASH_ENV` that prints does.
    banner = len(sys.argv) > 3 and sys.argv[3] == 'banner'
    os.makedirs(directory, mode=0o700, exist_ok=True)
    bash_env = os.path.join(directory, 'bash_env')
    with open(bash_env, 'w') as f:
        f.write('echo "Welcome to the check host."\nprintf "Last login: never"\n')
    # Present while the next save should be cut off half-way through its
    # upload, as a dropped connection would; renamed aside when it has been.
    cut_upload = os.path.join(directory, 'cut-next-upload')
    # Present, holding "<signal> <path>", while the next save should have
    # its shell sent that signal half-way through writing <path> in place,
    # as a connection dropping mid-install would; renamed aside when used.
    cut_install = os.path.join(directory, 'cut-next-install')
    # Present, holding a path, while the next save should find that path
    # turned into a directory just before its rename.
    dir_save = os.path.join(directory, 'dir-next-save')
    # Present, holding a path, while the next save's in-place install into
    # it should wait — `<path>.held` made, until `<path>.go` is — so that
    # another save of the file runs while this one is still going.
    hold_install = os.path.join(directory, 'hold-next-install')
    # Present, holding a path, while the next save should be hung up on in
    # the moment after its in-place write into it was proved whole.
    hup_write = os.path.join(directory, 'hup-after-write')
    # The stand-in commands those put in front of PATH. They act only when
    # their variable is set, and otherwise run the real command.
    stand_ins = os.path.join(directory, 'stand-ins')
    os.makedirs(stand_ins, exist_ok=True)
    for name, body in [
        ('cat', 'if [ -n "$CUT_TARGET" ]; then case "$2" in */terminal-save.*)\n'
                '  if [ "$(readlink /proc/$$/fd/1)" = "$CUT_TARGET" ]; then /usr/bin/head -c 3 "$2"; kill -"$CUT_SIGNAL" $PPID; exit 1; fi;;\n'
                'esac; fi\n'
                'if [ -n "$HOLD_TARGET" ]; then case "$2" in */terminal-save.*)\n'
                '  if [ "$(readlink /proc/$$/fd/1)" = "$HOLD_TARGET" ]; then : > "$HOLD_TARGET.held"; n=0;\n'
                '    while [ ! -e "$HOLD_TARGET.go" ] && [ $n -lt 600 ]; do /bin/sleep 0.05; n=$((n+1)); done; fi;;\n'
                'esac; fi\nexec /bin/cat "$@"\n'),
        ('cmp', 'if [ -n "$HUP_TARGET" ]; then case "$3" in */terminal-save.*)\n'
                '  if [ "$(readlink -f -- "$4")" = "$HUP_TARGET" ] && [ ! -e "$HUP_TARGET.hung" ]; then\n'
                '    /usr/bin/cmp "$@" || exit 1; : > "$HUP_TARGET.hung"; kill -HUP $PPID; exit 0; fi;;\n'
                'esac; fi\nexec /usr/bin/cmp "$@"\n'),
        ('mv', 'if [ -n "$DIR_TARGET" ] && [ "$1" != --help ] && [ -f "$DIR_TARGET" ]; then\n'
               '  /bin/mv -- "$DIR_TARGET" "$DIR_TARGET.aside" && /bin/mkdir -- "$DIR_TARGET"\nfi\nexec /bin/mv "$@"\n')]:
        with open(os.path.join(stand_ins, name), 'w') as f:
            f.write('#!/bin/sh\n' + body)
        os.chmod(os.path.join(stand_ins, name), 0o755)
    home = os.path.join(directory, 'home')
    os.makedirs(home, exist_ok=True)
    # The far side is this machine as this user, so everything a session
    # could write under "home" — config, caches, a helper's own state,
    # temporary files — is pointed into the throwaway directory instead.
    places = {name: os.path.join(directory, path) for name, path in [
        ('XDG_CONFIG_HOME', 'home/.config'), ('XDG_CACHE_HOME', 'home/.cache'),
        ('XDG_DATA_HOME', 'home/.local/share'), ('XDG_STATE_HOME', 'home/.local/state'),
        ('TMPDIR', 'tmp'), ('TERMINAL_REMOTE_AGENT_ROOT', 'home/.local/share/terminal/remote-agents')]}
    for path in places.values():
        os.makedirs(path, mode=0o700, exist_ok=True)
    host_key = os.path.join(directory, 'host_key')
    asyncssh.generate_private_key('ssh-ed25519').write_private_key(host_key)
    client_key = os.path.join(directory, 'client_key')
    key = asyncssh.generate_private_key('ssh-ed25519')
    key.write_private_key(client_key)
    os.chmod(client_key, 0o600)
    authorized = os.path.join(directory, 'authorized_keys')
    key.write_public_key(authorized)

    class Server(asyncssh.SSHServer):
        def begin_auth(self, username): return True
        def public_key_auth_supported(self): return auth == 'key'
        def password_auth_supported(self): return auth == 'password'
        def validate_password(self, username, password): return False

    def environment(process):
        connection = process.channel.get_connection()
        peer, sock = connection.get_extra_info('peername'), connection.get_extra_info('sockname')
        values = {'HOME': home, 'USER': os.environ.get('USER', 'user'), 'PATH': '/usr/local/bin:/usr/bin:/bin',
                  'SHELL': '/bin/sh', 'LANG': 'C.UTF-8', 'PS1': '$ ',
                  'GIT_CONFIG_NOSYSTEM': '1', **places,
                  'SSH_CONNECTION': f'{peer[0]} {peer[1]} {sock[0]} {sock[1]}'}
        if process.get_terminal_type(): values['TERM'] = process.get_terminal_type()
        return values

    async def handle(process):
        values = environment(process)
        if process.command is None and process.get_terminal_type():
            master, slave = pty.openpty()
            width, height, _, _ = process.get_terminal_size()
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', height or 24, width or 80, 0, 0))
            def setup():
                os.setsid()
                fcntl.ioctl(0, termios.TIOCSCTTY, 0)
            child = subprocess.Popen(['/bin/sh', '-i'], stdin=slave, stdout=slave, stderr=slave, cwd=home,
                                     env=values, preexec_fn=setup, close_fds=True)
            os.close(slave)
            # Pumped by hand: the session ends when the shell does, whatever
            # the client's input is doing.
            loop = asyncio.get_running_loop()
            closed = asyncio.Event()
            def readable():
                try:
                    data = os.read(master, 65536)
                except OSError:
                    data = b''
                if data:
                    process.stdout.write(data)
                else:
                    loop.remove_reader(master)
                    closed.set()
            loop.add_reader(master, readable)
            async def feed():
                try:
                    while True:
                        data = await process.stdin.read(65536)
                        if not data: break
                        os.write(master, data)
                except Exception:
                    pass
            feeding = asyncio.create_task(feed())
            while child.poll() is None and not closed.is_set():
                await asyncio.sleep(0.05)
            if child.poll() is None: child.kill()
            child.wait()
            feeding.cancel()
            loop.remove_reader(master)
            os.close(master)
            process.exit(child.returncode or 0)
            return
        command = process.command or 'exec /bin/sh'
        shell = ['/bin/sh', '-c', command]
        if banner:
            shell = ['/bin/bash', '-c', command]
            values = {**values, 'BASH_ENV': bash_env}
        cut = 'terminal-save' in str(command) and os.path.exists(cut_upload)
        if cut: os.rename(cut_upload, cut_upload + '.used')
        for marker, names in [(cut_install, ('CUT_SIGNAL', 'CUT_TARGET')), (dir_save, ('DIR_TARGET',)),
                              (hold_install, ('HOLD_TARGET',)), (hup_write, ('HUP_TARGET',))]:
            if 'terminal-save' in str(command) and os.path.exists(marker):
                with open(marker) as f:
                    fields = f.read().strip().split(' ', len(names) - 1)
                os.rename(marker, marker + '.used')
                values = {**values, **dict(zip(names, fields)), 'PATH': stand_ins + ':' + values['PATH']}
        child = await asyncio.create_subprocess_exec(
            *shell, cwd=home, env=values,
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        # Pumped by hand rather than redirected, so the exit status goes out
        # only after every byte the command wrote.
        async def feed():
            try:
                while True:
                    data = await process.stdin.read(65536)
                    if not data: break
                    if cut:
                        # Half the bytes, then the connection "drops": the
                        # command is hung up on mid-upload, as on a dropped
                        # link, and its input ends.
                        child.stdin.write(data[:len(data) // 2])
                        await child.stdin.drain()
                        await asyncio.sleep(0.2)
                        child.send_signal(signal.SIGHUP)
                        return
                    child.stdin.write(data)
                    await child.stdin.drain()
            except Exception:
                pass
            finally:
                try: child.stdin.close()
                except Exception: pass
        async def copy(source, target):
            while True:
                data = await source.read(65536)
                if not data: break
                target.write(data)
        feeding = asyncio.create_task(feed())
        await asyncio.gather(copy(child.stdout, process.stdout), copy(child.stderr, process.stderr))
        status = await child.wait()
        feeding.cancel()
        await process.stdout.drain()
        process.exit(status if status >= 0 else 255)

    async def main():
        server = await asyncssh.create_server(
            Server, '127.0.0.1', 0, server_host_keys=[host_key],
            authorized_client_keys=authorized if auth == 'key' else None,
            process_factory=handle, encoding=None, allow_scp=False,
            agent_forwarding=False, x11_forwarding=False)
        port = server.sockets[0].getsockname()[1]
        public = asyncssh.read_private_key(host_key).export_public_key().decode().strip()
        with open(os.path.join(directory, 'known_hosts'), 'w') as f:
            f.write(f'[127.0.0.1]:{port} {public}\n')
        with open(os.path.join(directory, 'ssh_config'), 'w') as f:
            f.write(f'Host testhost\n  HostName 127.0.0.1\n  Port {port}\n'
                    f'Host *\n  IdentityFile {client_key}\n  IdentitiesOnly yes\n  IdentityAgent none\n'
                    f'  UserKnownHostsFile {directory}/known_hosts\n  GlobalKnownHostsFile /dev/null\n'
                    f'  StrictHostKeyChecking yes\n  UpdateHostKeys no\n  CheckHostIP no\n  LogLevel ERROR\n')
        with open(os.path.join(directory, 'ready.part'), 'w') as f:
            f.write(f'{os.getpid()} {port}\n')
        os.rename(os.path.join(directory, 'ready.part'), os.path.join(directory, 'ready'))
        stop = asyncio.Event()
        for signum in (signal.SIGTERM, signal.SIGINT):
            asyncio.get_running_loop().add_signal_handler(signum, stop.set)
        # Gone with the check even when the check could not stop it — a
        # crash, a timeout — rather than listening on for good.
        parent = os.getppid()
        async def orphaned():
            while os.getppid() == parent:
                await asyncio.sleep(1)
            stop.set()
        asyncio.ensure_future(orphaned())
        await stop.wait()
        server.close()

    asyncio.run(main())
    """#

    /// stdout of `/usr/bin/ssh` with `arguments`, run straight from the
    /// check against the private server: what the far side sends before the
    /// panels' own framing takes it apart.
    static func run(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["SSH_AUTH_SOCK"] = nil
        environment["DISPLAY"] = nil
        process.environment = environment
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.runWithDefaultSignals()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// Whether `python3` can import `asyncssh` here.
    static func isAvailable() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", "import asyncssh"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.runWithDefaultSignals()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}

/// Watches, through the remote steps, every ssh of the check — the pane's,
/// Terminal's own, by an argument naming the check's directory — and every
/// destination the app builds, for an ssh agent outside the check's
/// directory: in the process's environment (`SSH_AUTH_SOCK`), on its
/// command line (`IdentityAgent=`), or in a destination's `agentSocket`.
/// What it finds is kept as process IDs and kinds, never the path, which
/// would be the user's.
final class AgentSocketWatch {
    let root: String
    private weak var check: ShellCheck?
    private var timer: GLibTimeout?
    private(set) var samples = 0
    private(set) var foreign: Set<String> = []

    init(root: String, check: ShellCheck) {
        self.root = root
        self.check = check
        timer = GLibTimeout(milliseconds: 250) { [weak self] in
            guard let self else { return false }
            sample()
            return true
        }
    }

    func sample() {
        guard let check, let shell = check.shell else { return }
        let destinations = shell.workspace.projects.flatMap(\.sessions).compactMap(\.remoteDestination)
            + [check.window.panelHost.location?.remote].compactMap { $0 }
        foreign.formUnion(Self.foreignAgents(root: root, destinations: destinations))
        samples += 1
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    /// What names an agent outside `root` now, as `ssh <pid> <where>` or
    /// `destination <host>`.
    static func foreignAgents(root: String, destinations: [RemoteShellDestination]) -> [String] {
        func isForeign(_ socket: String) -> Bool {
            !socket.isEmpty && socket != "none" && !socket.hasPrefix(root + "/")
        }
        var found: [String] = []
        for destination in destinations {
            if let socket = destination.agentSocket, isForeign(socket) { found.append("destination \(destination.host)") }
            if destination.reachOptions.contains(where: { isAgentOption($0, foreign: isForeign) }) {
                found.append("destination \(destination.host) IdentityAgent")
            }
        }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
        for pid in entries.compactMap(Int32.init) {
            guard processExecutablePath(pid: pid).map({ ($0 as NSString).lastPathComponent == "ssh" }) == true,
                  let arguments = processArguments(pid: pid), arguments.contains(where: { $0.contains(root) })
            else { continue }
            if arguments.contains(where: { isAgentOption($0, foreign: isForeign) }) {
                found.append("ssh \(pid) IdentityAgent")
            }
            let environment = FileManager.default.contents(atPath: "/proc/\(pid)/environ") ?? Data()
            for entry in environment.split(separator: 0) {
                // Copied out of the slice first: decoding a `Data` slice of a
                // `/proc` read in place crashed the check twice with
                // "UnsafeMutablePointer.initialize overlapping range" (Swift 6.4).
                let text = String(decoding: Array(entry), as: UTF8.self)
                if text.hasPrefix("SSH_AUTH_SOCK="), isForeign(String(text.dropFirst("SSH_AUTH_SOCK=".count))) {
                    found.append("ssh \(pid) environment")
                }
            }
        }
        return found
    }

    private static func isAgentOption(_ argument: String, foreign: (String) -> Bool) -> Bool {
        let prefix = "identityagent="
        guard argument.lowercased().hasPrefix(prefix) else { return false }
        return foreign(String(argument.dropFirst(prefix.count)))
    }
}

extension ShellCheck {
    /// Starts a server in a fresh `directory` and waits for it to listen.
    /// `auth` is `key` (the generated key only) or `password` (no key, so
    /// `BatchMode` cannot log in). With `banner`, every command runs under a
    /// login shell that greets on stdout first, as a `zshenv` or `BASH_ENV`
    /// that prints does.
    func startSSHServer(in directory: String, auth: String, banner: Bool = false) async throws -> CheckSSHServer {
        let script = "\(root)/fake-sshd.py"
        if !FileManager.default.fileExists(atPath: script) {
            try Data(CheckSSHServer.source.utf8).write(to: URL(fileURLWithPath: script))
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script, directory, auth] + (banner ? ["banner"] : [])
        process.currentDirectoryURL = URL(fileURLWithPath: "\(root)/tmp")
        var environment = ProcessInfo.processInfo.environment
        for name in ["SSH_AUTH_SOCK", "DISPLAY", "WAYLAND_DISPLAY", "DBUS_SESSION_BUS_ADDRESS"] {
            environment[name] = nil
        }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let log = "\(root)/tmp/sshd-\(auth).log"
        _ = FileManager.default.createFile(atPath: log, contents: nil)
        process.standardError = try FileHandle(forWritingTo: URL(fileURLWithPath: log))
        try process.runWithDefaultSignals()
        strays.append(StartedProcess(pid: process.processIdentifier))
        try await until("the private sshd (\(auth)) to listen", timeout: 15) {
            FileManager.default.fileExists(atPath: "\(directory)/ready")
        }
        let fields = ((try? String(contentsOfFile: "\(directory)/ready", encoding: .utf8)) ?? "")
            .split(whereSeparator: \.isWhitespace)
        guard fields.count == 2, let pid = Int32(fields[0]), let port = Int(fields[1]) else {
            throw CheckFailure("the private sshd wrote no port")
        }
        return CheckSSHServer(directory: directory, pid: pid, port: port)
    }

    /// PIDs of ssh processes whose arguments mention `marker`.
    func sshProcesses(mentioning marker: String) -> [Int32] {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
        return entries.compactMap(Int32.init).filter { pid in
            guard processExecutablePath(pid: pid).map({ ($0 as NSString).lastPathComponent == "ssh" }) == true
            else { return false }
            return processArguments(pid: pid)?.contains { $0.contains(marker) } == true
        }
    }

    /// The panels, the editor and the diff view following a terminal onto
    /// another host: a real ssh in the pane to the check's private server,
    /// a repository there with hostile file names, and then the connection
    /// going away, and a host that wants a password.
    func remoteFollowing() async throws {
        guard CheckSSHServer.isAvailable() else {
            print("[SKIP] python3 with asyncssh is not installed: no private ssh server to follow")
            return
        }
        // Remote agent probes would run their helper on the far side, which
        // is this machine: off for the step, whatever it points HOME at.
        let probes = shell?.settings.remoteAgentDiscovery
        shell?.settings.remoteAgentDiscovery = false
        defer { if let probes { shell?.settings.remoteAgentDiscovery = probes } }
        // Left as the review steps left them, for the relaunch to find.
        let home = try unwrap(workspace.selectedProject, "the first project")
        let (panel, visible, width) = (workspace.rightPanel, workspace.isRightPanelVisible, window.panelHost.width)
        let before = Set(workspace.projects.map(\.id))
        var servers: [StartedProcess] = []
        defer {
            for server in servers { server.send(SIGTERM) }
            for project in workspace.projects where !before.contains(project.id) {
                for case .file(let file) in project.tabs.flatMap(\.allContents) where file.isDirty {
                    file.document.discardChangesAndReload()
                }
                workspace.close(project)
            }
            workspace.select(projectID: home.id)
            (workspace.rightPanel, workspace.isRightPanelVisible, window.panelHost.width) = (panel, visible, width)
        }
        try await followRemote(servers: &servers)
    }

    private func followRemote(servers: inout [StartedProcess]) async throws {
        // Every command this host runs prints a greeting first, so each
        // listing, Git answer, read and save below is also one that a
        // chatty login shell must not corrupt.
        let server = try await startSSHServer(in: "\(root)/sshd-key", auth: "key", banner: true)
        servers.append(StartedProcess(pid: server.pid))
        let greeting = try await Task.detached { [server] in
            try CheckSSHServer.run(["-F", server.config, "-o", "BatchMode=yes", "testhost", "printf PAYLOAD"])
        }.value
        expect(greeting.hasPrefix("Welcome to the check host.\nLast login: never") && greeting.hasSuffix("PAYLOAD"),
               "the host's login shell greets on stdout before every command (\(greeting.debugDescription))")
        // No ssh of the check — the pane's, or Terminal's own — and no
        // destination the app builds names an agent outside the check: the
        // user's agent and keys are never offered to the check's server.
        try await expectAgentWatchSeesAForeignAgent()
        let agents = AgentSocketWatch(root: root, check: self)
        defer { agents.stop() }
        let remoteRepository = "\(server.home)/repo"
        // Names a careless shell, listing or terminal would act on.
        let hostile = ["-rf", "$(touch PWNED)", "it's here.txt", "line\nbreak.txt", "\u{1b}[31mred.txt", "--help"]
        try FileManager.default.createDirectory(atPath: remoteRepository, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: remoteRepository)
        for (key, value) in [("user.name", "Remote Check"), ("user.email", "remote-check@example.invalid"), ("commit.gpgsign", "false")] {
            try git(["config", key, value], in: remoteRepository)
        }
        try Data("on the far side\n".utf8).write(to: URL(fileURLWithPath: "\(remoteRepository)/remote.txt"))
        for name in hostile {
            try Data("hostile\n".utf8).write(to: URL(fileURLWithPath: "\(remoteRepository)/\(name)"))
        }
        try git(["add", "-A"], in: remoteRepository)
        try git(["commit", "-q", "-m", "remote initial"], in: remoteRepository)
        try Data("on the far side, changed\n".utf8).write(to: URL(fileURLWithPath: "\(remoteRepository)/remote.txt"))

        let project = workspace.newProject()
        let tab = try unwrap(project.selectedTab, "the remote project's tab")
        let session = try unwrap(project.selectedSession, "its terminal")
        try await untilGTKFocus(on: tab)
        try await untilPrompt(session)
        try await placeAndFocusWindow()
        let host = window.panelHost
        workspace.rightPanel = .files
        workspace.isRightPanelVisible = true
        try await until("the panels to follow the local shell") { host.location?.localPath != nil }

        // Into ssh: the destination is the pane's own ssh process.
        surface(session)?.sendText("ssh -F \(server.config) testhost\n")
        // Answered by the far side's shell only: this one has no SSH_CONNECTION.
        try await run("echo SSH-AT-${SSH_CONNECTION%% *}", in: session, expecting: "SSH-AT-127.0.0.1", timeout: 15)
        try await until("the pane's ssh to be recognized", timeout: 8) { session.remoteDestination?.host == "testhost" }
        let destination = try unwrap(session.remoteDestination, "the destination")
        expect(
            destination.reachOptions.starts(with: ["-S"]) && destination.reachOptions.contains("-F")
                && destination.reachOptions.contains("ClearAllForwardings=yes"),
            "the destination is read from the pane's ssh process, with Terminal's socket and safety options in front"
        )
        let socket = try unwrap(RemoteConnections.socketPath(of: destination), "the control socket's path")
        expect(socket.hasPrefix("\(root)/runtime/terminal/ssh/"), "the control socket is in the runtime directory (\(socket))")
        try await reportAsTheLocalShell(in: session)
        try await run("cd repo && echo IN-REMOTE-$((40+2))", in: session, expecting: "IN-REMOTE-42", timeout: 8)

        // Files: the remote directory, found through the shell's own
        // SSH_CONNECTION, since this shell reports no OSC 7.
        let files = try unwrap(filesPanel, "the Files panel")
        do {
            try await until("the panels to follow onto the host", timeout: 10) {
                host.location?.remote == destination && host.location?.root == .remote(.located(remoteRepository), destination)
            }
        } catch {
            let foreground = surface(session)?.foregroundPID ?? 0
            let connection = sshConnection(pid: foreground)
            let probe = await Task.detached { connection.map { GitCommand.shellDirectory(of: $0, on: destination) } }.value
            throw CheckFailure(
                "\(error): at \(String(describing: host.location?.root)), window active \(gtk_window_is_active(window.window) != 0), "
                    + "report \(session.remoteHost ?? "-") \(session.remoteWorkingDirectory ?? "-"), connection \(String(describing: connection)), "
                    + "foreground \(foreground) \(processExecutablePath(pid: foreground) ?? "-") started \(String(describing: processStartDate(pid: foreground))), "
                    + "sockets \(((try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(foreground)/fd")) ?? []).compactMap { try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(foreground)/fd/\($0)") }), "
                    + "asked again: \(String(describing: probe))"
            )
        }
        expect(true, "the panels follow the terminal onto the host, into the directory its shell is in")
        try await until("the remote tree", timeout: 10) { [self] in label("remote.txt", in: files.widget) != nil }
        expect(label("testhost:\(remoteRepository)", in: files.widget) != nil, "Files lists the remote directory, under host:path")
        let shown = descendants(of: files.widget, type: gtk_label_get_type())
            .filter { gtk_widget_get_mapped($0) != 0 }.map { Self.labelText($0) }
        let plain = hostile.filter { !$0.contains("\n") && !$0.contains("\u{1b}") }
        expect(
            plain.allSatisfy(shown.contains) && shown.contains { $0.hasSuffix("red.txt") } && shown.contains { $0.hasSuffix("break.txt") }
                && !shown.contains { $0.contains("\u{1b}") || $0.contains("\n") },
            "with every hostile name listed as a name, control characters drawn visibly (\(shown.filter { $0.contains(".txt") || $0.hasPrefix("-") || $0.hasPrefix("$") }))"
        )
        expect(!FileManager.default.fileExists(atPath: "\(remoteRepository)/PWNED")
            && !FileManager.default.fileExists(atPath: "\(root)/tmp/PWNED")
            && !FileManager.default.fileExists(atPath: "\(server.home)/PWNED"),
            "and none of them ran as a command")
        var info = stat()
        expect(
            lstat(socket, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
                && lstat("\(root)/runtime/terminal/ssh", &info) == 0 && info.st_mode & 0o777 == 0o700,
            "the panels' requests share one master, its socket in a 0700 directory"
        )
        try await shoot("remote-files")

        // Git: the repository there, read-only.
        workspace.rightPanel = .git
        let git = try unwrap(gitPanel, "the Git panel")
        try await until("the remote repository's status", timeout: 10) {
            git.model.isRepo && git.model.changedEntries.map(\.path) == ["remote.txt"]
        }
        // Waited for, not looked at once: the window's one Git model is
        // Files' and the toolbar's too, so it already holds the status when
        // the panel opens, and the panel draws it — the note included — on a
        // later main-loop turn (its renders are coalesced).
        let readOnlyNote = "Read-only: this repository is on testhost."
        let noteShown = (try? await until("the Git panel's read-only note") { [self] in
            label(readOnlyNote, in: git.widget) != nil
        }) != nil
        expect(!git.model.isEditable && noteShown, "Git shows the remote repository, read-only, and says so")
        try await shoot("remote-git")

        // Compare: the repository there, read-only.
        workspace.rightPanel = .compare
        let compare = try unwrap(comparePanel, "the Compare panel")
        try await until("the remote comparison", timeout: 10) { compare.model.isRepo && compare.model.remote == destination }
        expect(!compare.model.isEditable, "Compare works on the remote repository, read-only")

        // Info: this machine's processes — the pane's ssh — and a note that
        // the terminal is on the host.
        workspace.rightPanel = .info
        let infoView = try unwrap(self.infoPanel, "the Info panel")
        let note = "This terminal is connected to testhost. The processes and ports below are on this machine."
        try await until("the Info panel's ssh row and note", timeout: 8) { [self] in
            label("ssh", in: infoView.widget) != nil && label(note, in: infoView.widget) != nil
        }
        expect(true, "Info lists the pane's local ssh process and says the terminal is on testhost")
        try await shoot("remote-info")

        // The diff view: the unstaged change, side by side, read-only.
        host.services.openComparison(PanelComparison(
            repository: GitDirectory(remoteRepository, on: destination), path: "remote.txt", sides: .unstaged
        ))
        let diff = try await untilContent("the remote diff") { content -> CompareTab? in
            if case .diff(let compare) = content { return compare }
            return nil
        }
        do {
            try await until("both sides of the remote diff", timeout: 10) {
                diff.hasLoaded && diff.error == nil && diff.baseText == "on the far side\n"
                    && diff.workingText == "on the far side, changed\n"
            }
        } catch {
            throw CheckFailure("\(error): error \(diff.error ?? "none"), base \(diff.baseText.debugDescription), working \(diff.workingText.debugDescription), \(diff.document.content)")
        }
        expect(!diff.isEditable && diff.remoteHost == "testhost", "the diff view compares the remote file, read-only")
        try await shoot("remote-diff")

        // The editor: open, edit, save back over the same connection.
        let remoteFile = "\(remoteRepository)/remote.txt"
        host.services.openFile(.remote(path: remoteFile, destination: destination))
        let file = try await untilContent("the remote file's tab") { content -> FileTab? in
            if case .file(let file) = content, file.path == remoteFile { return file }
            return nil
        }
        let editor = try unwrap(fileSurface(file), "the remote file's editor")
        try await until("the remote text", timeout: 10) { editor.page == .text && editor.buffer.text == "on the far side, changed\n" }
        expect(!file.isReadOnly, "a remote file opens in the editor, editable")
        let input = try unwrap(input, "the injector")
        try await placeAndFocusWindow()
        editor.focus()
        try await until("the editor to take the keyboard") { [self] in focusedWidget() == editor.sourceView }
        input.tap(Keysym.home, holding: [Keysym.controlL])
        input.type("edited ")
        try await until("the edit") { file.isDirty }
        input.tap(UInt(Character("s").asciiValue!), holding: [Keysym.controlL])
        try await until("the remote save", timeout: 10) { !file.isDirty && !file.document.isSaving }
        expect(
            (try? String(contentsOfFile: remoteFile, encoding: .utf8)) == "edited on the far side, changed\n",
            "Ctrl+S saves it back over ssh"
        )
        // The connection drops half-way through a save's upload: the host's
        // file is exactly as it was, nothing is left beside it, and the
        // edit is still in the editor, unsaved.
        FileManager.default.createFile(atPath: "\(server.directory)/cut-next-upload", contents: nil)
        input.type("lost ")
        try await until("dirty for the cut save") { file.isDirty }
        input.tap(UInt(Character("s").asciiValue!), holding: [Keysym.controlL])
        try await until("the cut save to fail", timeout: 15) {
            !file.document.isSaving && file.document.saveError != nil
        }
        let besideFile = ((try? FileManager.default.contentsOfDirectory(atPath: remoteRepository)) ?? [])
            .filter { $0.hasPrefix(".remote.txt") }
        expect(
            (try? String(contentsOfFile: remoteFile, encoding: .utf8)) == "edited on the far side, changed\n"
                && besideFile.isEmpty && file.isDirty
                && !FileManager.default.fileExists(atPath: "\(server.directory)/cut-next-upload"),
            "a save cut off mid-upload leaves the host's file intact and the edit unsaved (\(editor.barMessage ?? ""), \(besideFile))"
        )
        try await shoot("remote-save-interrupted")
        // Saved again, whole: the edit lands, and the file is a new one
        // renamed into place, its mode kept.
        chmod(remoteFile, 0o640)
        var before = stat()
        _ = stat(remoteFile, &before)
        input.tap(UInt(Character("s").asciiValue!), holding: [Keysym.controlL])
        try await until("the save after the cut one", timeout: 10) { !file.isDirty && !file.document.isSaving }
        var after = stat()
        _ = stat(remoteFile, &after)
        expect(
            (try? String(contentsOfFile: remoteFile, encoding: .utf8)) == file.document.text
                && file.document.text.contains("lost ")
                && after.st_ino != before.st_ino && after.st_mode & 0o7777 == 0o640,
            "and the next save replaces it whole, keeping its mode"
        )
        // Changed on the host behind the editor: the save stops and asks.
        try Data("changed over there\n".utf8).write(to: URL(fileURLWithPath: remoteFile))
        input.type("again ")
        try await until("dirty again") { file.isDirty }
        input.tap(UInt(Character("s").asciiValue!), holding: [Keysym.controlL])
        try await until("the conflict", timeout: 10) { file.document.saveConflict && editor.barMessage == file.document.saveError }
        expect(
            (try? String(contentsOfFile: remoteFile, encoding: .utf8)) == "changed over there\n",
            "a save over a change made on the host is refused, and the host's copy kept (\(editor.barMessage ?? ""))"
        )
        try await shoot("remote-conflict")
        try await remoteSaveGuarantees(server: server, destination: destination)
        // Back on the terminal first, as the steps below start: the tabs
        // closed above left another tab selected.
        project.select(tabID: tab.id)
        try await untilGTKFocus(on: tab)
        try await remoteSaveRaces(server: server, destination: destination)
        // Outside the repository, so its status stays as the steps after
        // these expect.
        try await openingAPathPrintedOnTheHost(in: session, tab: tab, project: project, destination: destination,
                                               directory: server.home)
        try await resolvingPrintedPathsOnTheHost(in: session, tab: tab, project: project, destination: destination,
                                                 server: server, repository: remoteRepository)

        // Out of ssh and straight back in, inside one tick of the app's
        // watch: whatever close was issued for the old master is not
        // carried out on the new one, which the panels keep riding.
        project.select(tabID: tab.id)
        try await untilGTKFocus(on: tab)
        workspace.rightPanel = .files
        surface(session)?.sendText("exit\n")
        try await until("the pane to leave ssh for a moment", timeout: 8) { session.remoteDestination == nil }
        surface(session)?.sendText("ssh -F \(server.config) testhost\n")
        try await run("echo SSH-BACK-${SSH_CONNECTION%% *}", in: session, expecting: "SSH-BACK-127.0.0.1", timeout: 15)
        try await until("the pane's ssh recognized again", timeout: 8) { session.remoteDestination == destination }
        try await run("cd repo && echo BACK-IN-$((40+3))", in: session, expecting: "BACK-IN-43", timeout: 8)
        try await until("the remote tree again", timeout: 10) { [self] in
            host.location?.remote == destination && label("remote.txt", in: files.widget) != nil
                && lstat(socket, &info) == 0
        }
        // Two ticks of the watch, and the master is still there.
        let masterBefore = sshProcesses(mentioning: socket)
        await settle(4.5)
        let masterAfter = sshProcesses(mentioning: socket)
        expect(
            lstat(socket, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK && !masterAfter.isEmpty
                && Set(masterBefore).isSubset(of: Set(masterAfter)) && label("remote.txt", in: files.widget) != nil,
            "leaving ssh and coming straight back keeps the new master (\(masterBefore) → \(masterAfter))"
        )
        try await until("the remote file connected again", timeout: 8) { !file.document.isDisconnected }

        // The connection goes: the pane leaves ssh.
        project.select(tabID: tab.id)
        try await untilGTKFocus(on: tab)
        surface(session)?.sendText("exit\n")
        try await until("the pane to leave ssh", timeout: 8) { session.remoteDestination == nil }
        // Typed only once ssh is gone: its last act puts the terminal back
        // in its own mode, and input typed ahead of that can be dropped.
        try await run("echo BACK-\"[$SSH_CONNECTION]\"", in: session, expecting: "BACK-[]", timeout: 8)
        try await until("the remote panes to say they are disconnected", timeout: 8) {
            file.document.isDisconnected && diff.isDisconnected
        }
        expect(file.isReadOnly && file.isDirty, "the remote file goes read-only, keeping the unsaved edit")
        if let fileTab = project.tabs.first(where: { $0.allContents.contains { $0.id == file.id } }) {
            project.select(tabID: fileTab.id)
            try await until("the editor's bar to say so") {
                editor.barMessage == FileDocument.connectionLostMessage(host: "testhost")
            }
            expect(true, "and its editor says the connection is gone")
            try await shoot("remote-disconnected")
            project.select(tabID: tab.id)
        }
        try await until("the master to close", timeout: 8) { [self] in
            lstat(socket, &info) != 0 && sshProcesses(mentioning: socket).isEmpty
        }
        expect(true, "and Terminal's master to that host is closed")
        try await until("the panels back on this machine", timeout: 8) { host.location?.localPath != nil }
        expect(true, "and the panels come back to this machine")
        file.document.discardChangesAndReload()

        // A host that wants a password: BatchMode fails at once, and says so.
        let locked = try await startSSHServer(in: "\(root)/sshd-password", auth: "password")
        servers.append(StartedProcess(pid: locked.pid))
        workspace.rightPanel = .files
        surface(session)?.sendText("ssh -F \(locked.config) testhost\n")
        try await until("the pane's ssh to ask for a password", timeout: 10) { [self] in
            text(session).contains("assword:") && session.remoteDestination != nil
        }
        try await until("the Files panel to report the refusal", timeout: 10) { [self] in
            descendants(of: files.widget, type: gtk_label_get_type()).contains {
                gtk_widget_get_mapped($0) != 0 && Self.labelText($0).contains("Permission denied")
            }
        }
        expect(true, "a host that needs a password fails at once in the panel, with ssh's own reason")
        try await shoot("remote-password")
        surface(session)?.sendText("\u{3}")
        try await until("the pane out of ssh again", timeout: 8) { session.remoteDestination == nil }

        // Nothing of Terminal's left connected.
        try await until("no ssh of Terminal's left", timeout: 8) { [self] in
            sshProcesses(mentioning: "\(root)/runtime/terminal/ssh").isEmpty
        }
        expect(true, "no ssh process of Terminal's outlives the terminals that needed it")

        // Quitting with a terminal still in ssh: the master is closed, and
        // waited for, before the app goes. What `AppShell` runs at quit.
        surface(session)?.sendText("ssh -F \(server.config) testhost\n")
        try await run("echo SSH-AGAIN-${SSH_CONNECTION%% *}", in: session, expecting: "SSH-AGAIN-127.0.0.1", timeout: 15)
        try await until("the master again", timeout: 10) { lstat(socket, &info) == 0 }
        // In quit's order: the panels stop first, then the masters close —
        // with whatever requests were already on their way still going.
        window.panelHost.close()
        shell?.endRemoteFollowing()
        let left = sshProcesses(mentioning: socket).map { "\($0) \(processArguments(pid: $0) ?? [])" }
        expect(lstat(socket, &info) != 0 && left.isEmpty,
               "at quit every master Terminal opened is closed, before the app goes (\(left))")
        surface(session)?.sendText("exit\n")
        try await until("the pane out of ssh once more", timeout: 8) { session.remoteDestination == nil }
        agents.stop()
        // Counts only: a path found here would be the user's, and stays out
        // of the log.
        expect(agents.samples > 10 && agents.foreign.isEmpty,
               "no ssh command line, ssh environment or destination of the check named an agent outside it "
                   + "(\(agents.samples) samples, \(agents.foreign.count) found: \(agents.foreign.sorted()))")
    }

    /// A path the host printed, opened from the terminal's context menu
    /// while the pane is in ssh: a document on the host, read and saved over
    /// the terminal's connection — never this machine's file of the same
    /// name, which a save would overwrite. (The check's host is this
    /// machine, so the same path names a file on both sides; only the
    /// document's location tells which was opened.)
    private func openingAPathPrintedOnTheHost(
        in session: TerminalSession, tab: PaneTab, project: Project, destination: RemoteShellDestination,
        directory: String
    ) async throws {
        let printed = "\(directory)/printed.txt"
        try Data("printed on the host\n".utf8).write(to: URL(fileURLWithPath: printed))
        project.select(tabID: tab.id)
        try await untilGTKFocus(on: tab)
        // The link as the pane's pointer hands it over; whether the host's
        // program printed it on one line or wrapped it does not matter.
        let terminal = try unwrap(surface(session), "the ssh pane's surface")
        let link = PointerLink(value: printed, startLine: 0, startColumn: 0, endLine: 0, endColumn: printed.count)
        let model = terminal.clipboard.contextMenuModel(link: link)
        let labels = Self.menuLabels(model)
        g_object_unref(UnsafeMutableRawPointer(model))
        expect(labels.contains("New File Tab"), "an ssh pane's context menu offers a printed path as a file (\(labels))")
        g_action_group_activate_action(terminal.clipboard.menuActionGroup, "new-file-tab", nil)
        let opened = try await untilContent("the printed file's tab") { content -> FileTab? in
            if case .file(let file) = content, file.path == printed { return file }
            return nil
        }
        let editor = try unwrap(fileSurface(opened), "the printed file's editor")
        try await until("the printed file's text", timeout: 10) {
            editor.page == .text && editor.buffer.text == "printed on the host\n"
        }
        expect(
            opened.document.location == .remote(destination) && opened.file == .remote(path: printed, destination: destination),
            "New File Tab on a path printed in an ssh pane opens the host's file, over the connection (\(opened.document.location))"
        )
        workspace.selectedProject?.closeContent(.file(opened))
    }

    /// A path printed in an ssh pane is the host's from the start: a relative
    /// one resolves against the remote shell's directory, never this
    /// machine's, and the menu offers it without asking this machine's disk —
    /// a file only the host has is offered, and a name this machine happens
    /// to have is still looked for on the host, which says it is not there.
    /// (The check's host is this machine, so "only on the host" is a name in
    /// the remote shell's directory that the directory of the pane's local
    /// ssh process does not have.)
    private func resolvingPrintedPathsOnTheHost(
        in session: TerminalSession, tab: PaneTab, project: Project, destination: RemoteShellDestination,
        server: CheckSSHServer, repository: String
    ) async throws {
        let remoteDirectory = "\(server.home)/links"
        try FileManager.default.createDirectory(atPath: remoteDirectory, withIntermediateDirectories: true)
        let onlyThere = "\(remoteDirectory)/only-there.txt"
        try Data("only on the host\n".utf8).write(to: URL(fileURLWithPath: onlyThere))
        try Data("in the host's home\n".utf8).write(to: URL(fileURLWithPath: "\(server.home)/printed-home.txt"))
        project.select(tabID: tab.id)
        try await untilGTKFocus(on: tab)
        try await run("cd \(remoteDirectory) && echo IN-LINKS-$((40+4))", in: session, expecting: "IN-LINKS-44", timeout: 8)
        // Asked as a menu would ask, which also starts the enquiry.
        try await until("the remote shell's directory to be established", timeout: 10) {
            session.linkLocation == .remote(destination, directory: remoteDirectory)
        }
        let terminal = try unwrap(surface(session), "the ssh pane's surface")
        let ssh = try unwrap(terminal.foregroundPID, "the pane's ssh")
        let localDirectory = try FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(ssh)/cwd")
        // A file is written there below: only into the check's own
        // directory or its throwaway home, never the user's real one.
        let home = AppPaths.home()
        let isThrowawayHome = home != UserDirectories.passwordDatabaseHome()
            && (localDirectory == home || localDirectory.hasPrefix(home + "/"))
        guard localDirectory.hasPrefix(root + "/") || isThrowawayHome else {
            throw CheckFailure("the pane's ssh runs outside the check's directories (\(localDirectory))")
        }
        expect(
            localDirectory != remoteDirectory && !FileManager.default.fileExists(atPath: "\(localDirectory)/only-there.txt")
                && PaneLinkTarget(resolving: "only-there.txt", relativeTo: session.linkBaseDirectory, home: AppPaths.home()) == nil,
            "only-there.txt is in the remote shell's directory, not in this machine's (\(localDirectory))"
        )
        func link(_ value: String) -> PointerLink {
            PointerLink(value: value, startLine: 0, startColumn: 0, endLine: 0, endColumn: value.count)
        }
        func labels(_ value: String) -> [String] {
            let model = terminal.clipboard.contextMenuModel(link: link(value))
            defer { g_object_unref(UnsafeMutableRawPointer(model)) }
            return Self.menuLabels(model)
        }
        let onlyThereLabels = labels("only-there.txt:2")
        expect(
            onlyThereLabels.contains("New File Tab") && terminal.clipboard.menuLinkTarget == .hostFile(onlyThere),
            "an ssh pane's menu offers a relative path the host has, resolved in the remote shell's directory (\(onlyThereLabels))"
        )
        // On screen, for a look: the file items over a file this machine lacks.
        terminal.clipboard.showContextMenu(at: CGPoint(x: 80, y: 60), link: link("only-there.txt:2"))
        let popover = try unwrap(terminal.clipboard.contextMenuPopover, "the context menu's popover")
        try await until("the context menu to map") { gtk_widget_get_mapped(popover) != 0 }
        try await shoot("remote-link-menu", focus: false)
        gtk_popover_popdown(terminal_gtk_popover(popover))
        try await until("the context menu to unmap") { gtk_widget_get_mapped(popover) == 0 }
        g_action_group_activate_action(terminal.clipboard.menuActionGroup, "new-file-tab", nil)
        let opened = try await untilContent("the host-only file's tab") { content -> FileTab? in
            if case .file(let file) = content, file.path == onlyThere { return file }
            return nil
        }
        let editor = try unwrap(fileSurface(opened), "the host-only file's editor")
        try await until("the host-only file's text", timeout: 10) {
            editor.page == .text && editor.buffer.text == "only on the host\n"
        }
        expect(opened.file == .remote(path: onlyThere, destination: destination),
               "New File Tab opens the file only the host has, over the connection")
        project.select(tabID: tab.id)
        try await untilGTKFocus(on: tab)
        workspace.selectedProject?.closeContent(.file(opened))

        // A Ctrl-click follows the same rule: the host's file, opened there,
        // since nothing on this machine can reveal it.
        terminal.pointer.followLink(link("only-there.txt"))
        let clicked = try await untilContent("the Ctrl-clicked host file's tab") { content -> FileTab? in
            if case .file(let file) = content, file.path == onlyThere { return file }
            return nil
        }
        expect(clicked.file == .remote(path: onlyThere, destination: destination),
               "a Ctrl-click on a path the host has opens the host's file, resolved in the remote shell's directory")
        project.select(tabID: tab.id)
        try await untilGTKFocus(on: tab)
        workspace.selectedProject?.closeContent(.file(clicked))

        // A name this machine has beside the pane's ssh, and the host does
        // not: looked for on the host, which says it is not there.
        try Data("this machine's\n".utf8).write(to: URL(fileURLWithPath: "\(localDirectory)/local-only.txt"))
        let missingPath = "\(remoteDirectory)/local-only.txt"
        let localOnlyLabels = labels("./local-only.txt")
        expect(
            localOnlyLabels.contains("New File Tab") && terminal.clipboard.menuLinkTarget == .hostFile(missingPath),
            "a name only this machine has is still the host's path (\(String(describing: terminal.clipboard.menuLinkTarget)))"
        )
        g_action_group_activate_action(terminal.clipboard.menuActionGroup, "new-file-tab", nil)
        let missing = try await untilContent("the missing file's tab") { content -> FileTab? in
            if case .file(let file) = content, file.path == missingPath { return file }
            return nil
        }
        let missingEditor = try unwrap(fileSurface(missing), "the missing file's editor")
        try await until("the tab to say the file cannot be read", timeout: 10) {
            if case .unavailable = missing.document.content {
                return missingEditor.page == .placeholder && !missingEditor.placeholderText.isEmpty
            }
            return false
        }
        expect(
            missing.file == .remote(path: missingPath, destination: destination)
                && !FileManager.default.fileExists(atPath: missingPath),
            "and choosing it opens the host's file, which says it cannot be read (\(missingEditor.placeholderText))"
        )
        try await shoot("remote-link-missing")
        project.select(tabID: tab.id)
        try await untilGTKFocus(on: tab)
        workspace.selectedProject?.closeContent(.file(missing))

        // `~` is the host's home, as the host names it; another account's
        // `~name` only the host's database knows, and is offered as nothing.
        let homeLabels = labels("~/printed-home.txt")
        expect(homeLabels.contains("New File Tab"), "a path under the host's home is offered (\(homeLabels))")
        g_action_group_activate_action(terminal.clipboard.menuActionGroup, "new-file-tab", nil)
        let inHome = try await untilContent("the home file's tab", timeout: 10) { content -> FileTab? in
            if case .file(let file) = content, file.path == "\(server.home)/printed-home.txt" { return file }
            return nil
        }
        let homeEditor = try unwrap(fileSurface(inHome), "the home file's editor")
        try await until("the home file's text", timeout: 10) {
            homeEditor.page == .text && homeEditor.buffer.text == "in the host's home\n"
        }
        expect(inHome.file == .remote(path: "\(server.home)/printed-home.txt", destination: destination),
               "~/… opens under the home the host names, over the connection")
        project.select(tabID: tab.id)
        try await untilGTKFocus(on: tab)
        workspace.selectedProject?.closeContent(.file(inHome))
        let otherAccount = labels("~root/x")
        expect(!otherAccount.contains("New File Tab"), "another account's ~name inside ssh is not offered (\(otherAccount))")

        try await run("cd \(repository) && echo BACK-IN-REPO-$((40+5))", in: session, expecting: "BACK-IN-REPO-45", timeout: 8)
    }

    /// What the pane's own shell prints when its prompt is read only after a
    /// line typed ahead of it has started ssh: its OSC 7 — this machine's
    /// name, its own directory — arriving while ssh has the terminal. Here
    /// the host has this machine's name too, so nothing in the report tells
    /// it from the far end's but the directory: written straight to the
    /// pane's terminal, as the shell's write lands there, while the far
    /// shell reports nothing. Taken for the far end's, it would hold the
    /// panels at this machine's path on the host for good.
    private func reportAsTheLocalShell(in session: TerminalSession) async throws {
        let shell = try unwrap(surface(session)?.childPID, "the pane's shell")
        let terminal = try FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(shell)/fd/0")
        let directory = try FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(shell)/cwd")
        // `$HOSTNAME`, as the shell's PROMPT_COMMAND prints it.
        var name = [CChar](repeating: 0, count: 256)
        guard gethostname(&name, name.count - 1) == 0 else { throw CheckFailure("no host name") }
        let handle = try unwrap(FileHandle(forWritingAtPath: terminal), "the pane's terminal \(terminal)")
        handle.write(Data("\u{1b}]7;file://\(String(cString: name))\(directory)\u{07}".utf8))
        try handle.close()
        await settle(0.5)
    }

    /// The watch below, shown a process it must catch: an "ssh" of the
    /// check's own whose environment names an agent outside the check — a
    /// path that does not exist, so nothing is reached.
    private func expectAgentWatchSeesAForeignAgent() async throws {
        let bin = "\(root)/agent-watch-bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: "\(bin)/ssh") {
            try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: "\(bin)/ssh")
        }
        let decoy = Process()
        decoy.executableURL = URL(fileURLWithPath: "\(bin)/ssh")
        decoy.arguments = ["30"]
        decoy.environment = ["PATH": "/usr/bin:/bin", "SSH_AUTH_SOCK": "/nonexistent/terminal-check-decoy-agent"]
        try decoy.runWithDefaultSignals()
        let pid = decoy.processIdentifier
        let started = StartedProcess(pid: pid)
        defer {
            started.send(SIGKILL)
            decoy.waitUntilExit()
        }
        try await until("the decoy ssh to start") { processArguments(pid: pid) != nil }
        let found = AgentSocketWatch.foreignAgents(root: root, destinations: [])
        expect(found.contains { $0.hasPrefix("ssh \(pid) ") },
               "the agent watch catches an ssh of the check whose environment names an agent outside it")
    }

    /// Waits for the selected project's focused content to be what `match`
    /// recognizes, and returns it.
    func untilContent<T>(_ what: String, timeout: Double = 8, _ match: @escaping (PaneContent) -> T?) async throws -> T {
        var found: T?
        try await until(what, timeout: timeout) { [self] in
            found = workspace.selectedProject?.focusedContent.flatMap(match)
            return found != nil
        }
        return try unwrap(found, what)
    }
}
