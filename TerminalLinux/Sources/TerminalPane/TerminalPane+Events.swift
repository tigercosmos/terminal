//
//  TerminalPane+Events.swift
//  TerminalLinux
//

import AlacrittyHost
import Foundation
import GtkInterop

extension TerminalPane {
    /// The session's events, on the main actor. Owners hear about each
    /// through the delegate, outside GTK's snapshot: events arrive from the
    /// main queue, never from inside a render.
    func handle(_ event: AlacrittySession.Event) {
        switch event {
        case .wakeup:
            outputDidArrive()
        case .title(let title):
            if !title.isEmpty { delegate?.terminalPane(self, didChangeTitle: title) }
        case .bell:
            delegate?.terminalPaneDidRingBell(self)
        case .exit:
            // The shell is gone; nothing will type into this pane again.
            blinkTimer?.cancel()
            blinkTimer = nil
            directoryTimer?.cancel()
            directoryTimer = nil
            cursorVisible = true
            requestRedraw(fullDamage: false)
            delegate?.terminalPaneDidClose(self, processAlive: false)
        case .clipboardStore(let text):
            onClipboardStore?(text)
        case .clipboardLoad(let requestID):
            resolveClipboardLoad(requestID: requestID)
        case .workingDirectory(let payload):
            workingDirectoryDidArrive(payload)
        case let .progress(state, percent):
            guard let state = TerminalPaneProgressState(rawValue: state) else { break }
            delegate?.terminalPane(self, didReportProgress: state, percent: percent)
        case .notification(let body):
            guard !body.isEmpty else { break }
            delegate?.terminalPane(self, didRequestDesktopNotification: "", body: body)
        case .shellPromptStart:
            delegate?.terminalPane(self, didReportShellIntegration: .promptStart)
        case .shellCommandStart:
            delegate?.terminalPane(self, didReportShellIntegration: .commandStart)
        case .shellCommandExecuting:
            delegate?.terminalPane(self, didReportShellIntegration: .commandExecuting)
        case .shellCommandFinished(let code):
            delegate?.terminalPane(self, didReportShellIntegration: .commandFinished(exitCode: code.map(Int.init)))
        case .mouseShape(let name):
            // Unknown names leave the pointer alone rather than quietly
            // becoming an arrow, as on macOS.
            guard Self.pointerShapeNames.contains(name), name != pointerShapeName else { break }
            pointerShapeName = name
            onPointerShapeChange?(name)
        }
        eventObserver?(event)
    }

    /// The CSS cursor keywords OSC 22 may name: the macOS view's list, every
    /// one of which `gdk_cursor_new_from_name` knows.
    static let pointerShapeNames: Set<String> = [
        "default", "help", "pointer", "context-menu", "progress", "wait", "cell", "crosshair",
        "text", "vertical-text", "alias", "copy", "move", "no-drop", "not-allowed", "grab",
        "grabbing", "all-scroll", "col-resize", "row-resize", "n-resize", "e-resize", "s-resize",
        "w-resize", "ne-resize", "nw-resize", "se-resize", "sw-resize", "ew-resize", "ns-resize",
        "nesw-resize", "nwse-resize", "zoom-in", "zoom-out",
    ]

    private func resolveClipboardLoad(requestID: UInt64) {
        guard let onClipboardLoad else {
            // Nobody owns clipboard policy yet: refuse rather than leave the
            // program's read hanging.
            session?.resolveClipboard(requestID: requestID, contents: "", approved: false)
            return
        }
        let session = session
        onClipboardLoad(TerminalPaneClipboardRequest(requestID: requestID) { [weak session] contents, approved in
            session?.resolveClipboard(requestID: requestID, contents: contents, approved: approved)
        })
    }

    /// OSC 7. A report from the far end of ssh is passed on as not local
    /// but kept apart from the shell's own: the shell's directory comes back
    /// when ssh ends, as the macOS `TerminalSession` keeps `remoteWorkingDirectory`
    /// beside `workingDirectory`. A local report wins over polling for good.
    private func workingDirectoryDidArrive(_ payload: String) {
        let insideSSH = foregroundIsSSH
        // Nil too for a report naming no host while ssh is in front
        // (`resolve`): it is ignored, and polling `/proc` carries on.
        guard var directory = TerminalWorkingDirectory.resolve(
            payload, localHostNames: localHostNames, insideSSH: insideSSH
        ) else { return }
        // The shell's own prompt report, read after the command it started
        // took the terminal (`isShellsOwn`): not the far end's, and passed
        // on without its host, so the session — which judges by what is in
        // front when it hears it — cannot take it for the far end's either.
        // A process just forked to run ssh is not ssh yet, so this is
        // checked whatever `insideSSH` says.
        if let session, let shell = session.childPID, session.foregroundPID != shell,
           directory.isShellsOwn(
               shellDirectory: Self.processWorkingDirectory(pid: shell), localHostNames: localHostNames
           ) {
            if insideSSH { return }
            directory.host = nil
        }
        // Inside ssh what is left names a host, and is the far end's.
        if insideSSH {
            showsRemoteDirectory = true
            report(directory)
            updateDirectoryPolling()
            return
        }
        showsRemoteDirectory = false
        usesOSCWorkingDirectory = true
        localOSCDirectory = directory
        directoryTimer?.cancel()
        directoryTimer = nil
        report(directory)
    }

    /// Whether the foreground job is ssh — what tells a report naming another
    /// machine from a shell whose machine was renamed under it. Read from the
    /// process each time, like the macOS `remoteDestination`: the user can
    /// leave the remote host at any moment.
    var foregroundIsSSH: Bool {
        guard let session, let foreground = session.foregroundPID, foreground != session.childPID,
              let executable = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(foreground)/exe")
        else { return false }
        return (executable as NSString).lastPathComponent == "ssh"
    }

    private func report(_ directory: TerminalWorkingDirectory) {
        guard directory != lastReportedDirectory else { return }
        lastReportedDirectory = directory
        delegate?.terminalPane(self, didChangeWorkingDirectory: directory)
    }

    // MARK: - Working directory without OSC 7

    /// Until the shell reports OSC 7, the foreground process's directory
    /// stands in, polled once a second while the pane has focus — the macOS
    /// view's fallback, which keeps a shell without integration useful. While
    /// a remote directory is shown the poll watches for ssh ending instead.
    func updateDirectoryPolling() {
        let shouldPoll = (!usesOSCWorkingDirectory || showsRemoteDirectory) && hasEffectiveFocus
            && !isClosed && session?.hasExited == false
        guard shouldPoll else {
            directoryTimer?.cancel()
            directoryTimer = nil
            return
        }
        // A pane that was unfocused may have changed directories since its
        // last poll; catch up before waiting for the first tick.
        pollWorkingDirectory()
        guard directoryTimer == nil else { return }
        directoryTimer = GLibTimeout(milliseconds: 1000) { [weak self] in
            guard let self else { return false }
            pollWorkingDirectory()
            // Ssh ending in a shell that reports OSC 7 ends the poll.
            return directoryTimer != nil
        }
    }

    private func pollWorkingDirectory() {
        if showsRemoteDirectory {
            guard !foregroundIsSSH else { return }
            // Back from ssh: the shell's own directory again — its last OSC 7,
            // or, for a shell without integration, the poll's answer below.
            showsRemoteDirectory = false
            if usesOSCWorkingDirectory {
                if let localOSCDirectory { report(localOSCDirectory) }
                updateDirectoryPolling()
                return
            }
        }
        guard !usesOSCWorkingDirectory, let session else { return }
        // The foreground job's directory, falling back to the shell's — a
        // long-running command should not blank the label.
        let path = [session.foregroundPID, session.childPID].lazy
            .compactMap { $0.flatMap(Self.processWorkingDirectory(pid:)) }
            .first
        guard let path else { return }
        report(TerminalWorkingDirectory(path: path, host: nil, isLocal: true))
    }

    /// `/proc/<pid>/cwd`. Nil for a process that is gone or not ours to read.
    static func processWorkingDirectory(pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        return try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/cwd")
    }
}
