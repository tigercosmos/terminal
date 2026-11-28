//
//  SelectionHelper.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import GtkInterop
import TerminalCore

// The second process. A selection read back by the process that set it is
// answered from GDK's own cache without touching the X server, which proves
// nothing; so the check re-executes itself to own a selection, or to read one,
// from outside. Both modes pass through `NestedDisplay` like the check itself.
//
//   --helper own clipboard|primary [--text B64] [--uri-list B64] [--image]
//   --helper read clipboard|primary
//
// An owner prints `OWNED` once the X server has its claim, then serves
// requests until its standard input closes or it is killed. A reader waits up
// to three seconds for the owner's targets, then prints `TEXT <base64>` or
// `NONE` and exits.

enum SelectionHelper {
    static func run(_ arguments: [String], display: String) -> Never {
        guard let index = arguments.firstIndex(of: "--helper"), arguments.indices.contains(index + 2) else {
            NestedDisplay.refuse("--helper needs a mode and a selection", program: "pane-clipboard-check")
        }
        let mode = arguments[index + 1]
        let which = arguments[index + 2]
        gtk_init()
        NestedDisplay.verifyOpened(display, program: "pane-clipboard-check")
        let gdkDisplay = gdk_display_get_default()!
        let selection = which == "primary"
            ? gdk_display_get_primary_clipboard(gdkDisplay)!
            : gdk_display_get_clipboard(gdkDisplay)!

        func decoded(_ flag: String) -> Data? {
            CheckArguments.value(after: flag, in: arguments).flatMap { Data(base64Encoded: $0) }
        }

        switch mode {
        case "own":
            var providers: [UnsafeMutablePointer<GdkContentProvider>] = []
            if let uriList = decoded("--uri-list") {
                providers.append(bytesProvider("text/uri-list", uriList))
            }
            if arguments.contains("--image") {
                providers.append(bytesProvider("image/png", onePixelPNG))
            }
            if let text = decoded("--text") {
                // Both spellings X11 clients look for, as GTK offers text.
                providers.append(bytesProvider("text/plain;charset=utf-8", text))
                providers.append(bytesProvider("text/plain", text))
            }
            // The union takes over each provider's reference.
            var list: [UnsafeMutablePointer<GdkContentProvider>?] = providers
            let union = gdk_content_provider_new_union(&list, gsize(list.count))
            _ = gdk_clipboard_set_content(selection, union)
            gdk_display_sync(gdkDisplay)
            print("OWNED")
            fflush(stdout)
            // The parent closing the pipe — or dying — ends the owner, so no
            // owner outlives the check.
            g_unix_fd_add(0, GIOCondition(rawValue: G_IO_IN.rawValue | G_IO_HUP.rawValue), { _, _, _ in
                var byte: UInt8 = 0
                if read(0, &byte, 1) <= 0 { exit(0) }
                return 1
            }, nil)
            g_main_loop_run(g_main_loop_new(nil, 0))
            exit(0)
        case "read":
            readAndExit(selection)
        default:
            NestedDisplay.refuse("unknown helper mode \(mode)", program: "pane-clipboard-check")
        }
    }

    private static func bytesProvider(_ mimeType: String, _ data: Data) -> UnsafeMutablePointer<GdkContentProvider> {
        let bytes = data.withUnsafeBytes { g_bytes_new($0.baseAddress, gsize($0.count)) }
        defer { g_bytes_unref(bytes) }
        return gdk_content_provider_new_for_bytes(mimeType, bytes)!
    }

    /// GDK learns another owner's targets asynchronously after it starts, so
    /// the reader waits for them before asking for text.
    private static func readAndExit(_ selection: OpaquePointer) -> Never {
        var waited = 0
        _ = GLibTimeout(milliseconds: 20) {
            waited += 20
            let formats = gdk_clipboard_get_formats(selection)
            var count = 0
            let hasFormats = formats.map { gdk_content_formats_get_mime_types($0, &count) != nil && count > 0 }
                ?? false
            guard hasFormats || waited >= 3000 else { return true }
            gdk_clipboard_read_text_async(selection, nil, { source, result, _ in
                var error: UnsafeMutablePointer<GError>?
                let text = gdk_clipboard_read_text_finish(OpaquePointer(source), result, &error)
                if let text {
                    print("TEXT \(Data(String(cString: text).utf8).base64EncodedString())")
                } else {
                    print("NONE")
                }
                fflush(stdout)
                exit(0)
            }, nil)
            return false
        }
        g_main_loop_run(g_main_loop_new(nil, 0))
        exit(1)
    }

    /// A valid 1×1 PNG, so an owner offering an image offers a real one.
    private static let onePixelPNG = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg=="
    )!
}

// MARK: - The parent's side

/// The path to re-execute: this very binary.
private let helperExecutable = URL(fileURLWithPath: "/proc/self/exe").resolvingSymlinksInPath().path

/// A second process owning a selection until stopped.
final class SelectionOwner {
    let process: Process
    private let input: Pipe
    /// What the signals below go to: this owner, while it is still running.
    private let started: StartedProcess

    private init(process: Process, input: Pipe) {
        self.process = process
        self.input = input
        started = StartedProcess(pid: process.processIdentifier)
    }

    var pid: Int32 { process.processIdentifier }

    /// Starts an owner and returns once it holds the selection.
    static func start(
        display: String, selection: String, text: String? = nil, uriList: String? = nil, image: Bool = false
    ) async throws -> SelectionOwner {
        var arguments = ["--display", display, "--helper", "own", selection]
        if let text { arguments += ["--text", Data(text.utf8).base64EncodedString()] }
        if let uriList { arguments += ["--uri-list", Data(uriList.utf8).base64EncodedString()] }
        if image { arguments.append("--image") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helperExecutable)
        process.arguments = arguments
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.runWithDefaultSignals()
        let handle = output.fileHandleForReading
        let line = await Task.detached { () -> String in
            var collected = Data()
            while !collected.contains(0x0a) {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                collected.append(chunk)
            }
            return String(decoding: collected, as: UTF8.self)
        }.value
        guard line.hasPrefix("OWNED") else {
            throw CheckFailure("the owner process did not take \(selection) (it said \"\(line)\")")
        }
        return SelectionOwner(process: process, input: input)
    }

    /// Stops answering, as an owner whose main loop is stuck would.
    func suspend() { started.send(SIGSTOP) }
    func resume() { started.send(SIGCONT) }

    /// Ends the owner; the selection then has no owner at all.
    func stop() async {
        started.send(SIGCONT)
        try? input.fileHandleForWriting.close()
        started.send(SIGTERM)
        let process = process
        await Task.detached { process.waitUntilExit() }.value
    }
}

/// What another process reads from `selection` — the X server's answer, not
/// this process's cache. Nil when it read nothing.
func readSelectionFromAnotherProcess(display: String, selection: String) async throws -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: helperExecutable)
    process.arguments = ["--display", display, "--helper", "read", selection]
    let output = Pipe()
    process.standardOutput = output
    try process.runWithDefaultSignals()
    let handle = output.fileHandleForReading
    let text = await Task.detached { () -> String in
        let data = handle.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }.value
    let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if line == "NONE" { return nil }
    guard line.hasPrefix("TEXT "), let data = Data(base64Encoded: String(line.dropFirst(5))) else {
        throw CheckFailure("the reader process said \"\(line)\"")
    }
    return String(decoding: data, as: UTF8.self)
}
