//
//  GLibLogCounter.swift
//  TerminalLinux
//

import CGtk
import Foundation

/// Counts what GLib logs before passing every message on to its own
/// writer, so a critical from GTK fails a check rather than scrolling past:
/// criticals, warnings, and GTK's "Trying to snapshot … without a current
/// allocation" warning — a widget queued for layout in the middle of a
/// paint, as the diff's shared scroll adjustment once made its columns —
/// which the shell check fails on too.
package enum GLibLogCounter {
    nonisolated(unsafe) package static var criticals = 0
    nonisolated(unsafe) package static var warnings = 0
    nonisolated(unsafe) package static var snapshotsWithoutAllocation = 0

    package static func install() {
        g_log_set_writer_func({ level, fields, count, _ in
            if level.rawValue & G_LOG_LEVEL_CRITICAL.rawValue != 0 {
                GLibLogCounter.criticals += 1
            } else if level.rawValue & G_LOG_LEVEL_WARNING.rawValue != 0 {
                GLibLogCounter.warnings += 1
                if let fields,
                   GLibLogCounter.message(in: fields, count: Int(count))?.contains("without a current allocation") == true {
                    GLibLogCounter.snapshotsWithoutAllocation += 1
                }
            }
            return g_log_writer_default(level, fields, count, nil)
        }, nil, nil)
    }

    /// The counts, as a summary prints them.
    package static var summary: String { "GLib criticals: \(criticals), warnings: \(warnings)" }

    /// A failure of the run for each critical logged, if any was.
    package static func recordCriticals(in report: CheckReport) {
        if criticals > 0 { report.record("GLib logged \(criticals) critical(s)") }
    }

    /// The `MESSAGE` field of a structured log entry.
    nonisolated static func message(in fields: UnsafePointer<GLogField>, count: Int) -> String? {
        for index in 0..<count {
            let field = fields[index]
            guard let key = field.key, String(cString: key) == "MESSAGE", let value = field.value else { continue }
            let bytes = value.assumingMemoryBound(to: CChar.self)
            return field.length < 0
                ? String(cString: bytes)
                : String(decoding: UnsafeRawBufferPointer(start: value, count: Int(field.length)), as: UTF8.self)
        }
        return nil
    }
}
