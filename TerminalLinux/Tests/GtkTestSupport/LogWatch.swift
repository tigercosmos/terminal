//
//  LogWatch.swift
//  TerminalLinux
//

import CGtk
import Foundation
import Testing

/// Every GLib warning and critical logged in the test process, kept so a
/// test can fail on one its code caused (`NoNewProblems`), and passed on to
/// GLib's own writer.
///
/// Installed once a process, the first way asked:
/// - `.handlers`: a handler for each of `domains`, at critical and warning,
///   each message passed on to GLib's default handler so it is still printed
///   and still reaches any writer another suite installed — GLib allows one
///   writer per process, and a run of every target in one process has one
///   already. A handler does not see GTK's own structured `g_critical`
///   calls; the `g_return_if_fail` checks, which are what misuse of the API
///   trips, go through `g_log` and are seen;
/// - `.writer`: GLib's structured writer, every domain, at error, critical
///   and warning. GTK logs through the structured API, which only a writer
///   sees — the shell check's log watch is one too. GLib allows one writer
///   per process, set before GTK initializes, which a target's
///   `TestDisplay` does; each test target runs in a process of its own.
public enum LogWatch {
    public enum Mode {
        case handlers, writer
    }

    nonisolated private static let lock = NSLock()
    nonisolated(unsafe) private static var messages: [String] = []
    private static var isInstalled = false

    public static let domains = ["Gtk", "Gdk", "GLib", "GLib-GObject", "GLib-GIO", "Adwaita", "Pango"]

    public static func install(_ mode: Mode) {
        guard !isInstalled else { return }
        isInstalled = true
        switch mode {
        case .handlers:
            let levels = GLogLevelFlags(rawValue: G_LOG_LEVEL_CRITICAL.rawValue | G_LOG_LEVEL_WARNING.rawValue)
            for domain in domains {
                g_log_set_handler(domain, levels, logHandler, nil)
            }
        case .writer:
            g_log_set_writer_func(logWriter, nil, nil)
        }
    }

    /// Warnings and criticals logged so far, `domain: message` each.
    nonisolated public static var problems: [String] {
        lock.lock()
        defer { lock.unlock() }
        return messages
    }

    nonisolated static func record(_ message: String) {
        lock.lock()
        messages.append(message)
        lock.unlock()
    }
}

private nonisolated func logHandler(
    _ domain: UnsafePointer<gchar>?, _ level: GLogLevelFlags, _ message: UnsafePointer<gchar>?, _ data: gpointer?
) {
    let text = (domain.map { String(cString: $0) } ?? "") + ": " + (message.map { String(cString: $0) } ?? "")
    LogWatch.record(text)
    g_log_default_handler(domain, level, message, data)
}

private nonisolated func logWriter(
    _ level: GLogLevelFlags, _ fields: UnsafePointer<GLogField>?, _ count: gsize, _ data: gpointer?
) -> GLogWriterOutput {
    let serious = G_LOG_LEVEL_CRITICAL.rawValue | G_LOG_LEVEL_WARNING.rawValue | G_LOG_LEVEL_ERROR.rawValue
    if level.rawValue & serious != 0, let fields {
        var domain = ""
        var message = ""
        for index in 0..<Int(count) {
            guard let key = fields[index].key, let value = fields[index].value else { continue }
            let bytes = value.assumingMemoryBound(to: CChar.self)
            let text = fields[index].length < 0
                ? String(cString: bytes)
                : String(decoding: UnsafeRawBufferPointer(start: value, count: Int(fields[index].length)), as: UTF8.self)
            switch String(cString: key) {
            case "GLIB_DOMAIN": domain = text
            case "MESSAGE": message = text
            default: break
            }
        }
        LogWatch.record("\(domain): \(message)")
    }
    return g_log_writer_default(level, fields, count, data)
}

/// The warnings and criticals logged since it was made; a test makes one
/// first and checks it last, so whatever the test did logged nothing.
public struct NoNewProblems {
    private let before = LogWatch.problems.count

    public init() {}

    public func check(sourceLocation: SourceLocation = #_sourceLocation) {
        let new = LogWatch.problems.dropFirst(before)
        #expect(new.isEmpty, "GLib logged: \(Array(new))", sourceLocation: sourceLocation)
    }
}
