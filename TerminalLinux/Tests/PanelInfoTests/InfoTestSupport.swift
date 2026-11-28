//
//  InfoTestSupport.swift
//  TerminalLinux
//

import CGtk
import Foundation
import Glibc
import GtkTestSupport
import TerminalCore
import TestScratch

@testable import PanelInfo

/// A directory laid out like `/proc`: what the kernel would show for a
/// shell and the processes under it, field for field, including the parts
/// a process chooses itself. A fresh directory under the temporary
/// directory each time, left for the system to clear: the tests delete
/// nothing.
struct FakeProc {
    let root: String

    init() throws {
        // `proc` beside the scratch directory's marker, so only what a test
        // writes is in the table.
        root = ScratchDirectory.make(prefix: "panel-info-proc").path + "/proc"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false)
        try uptime(seconds: 1000)
    }

    var table: LinuxProcessTable { LinuxProcessTable(root: root) }

    func reader(user: uid_t = 1000) -> InfoReader { InfoReader(table: table, user: user) }

    func write(_ path: String, _ text: String) throws {
        let url = URL(fileURLWithPath: "\(root)/\(path)")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func link(_ path: String, to target: String) throws {
        let url = URL(fileURLWithPath: "\(root)/\(path)")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
    }

    func uptime(seconds: Double) throws {
        try write("uptime", "\(seconds) 0.00\n")
    }

    /// A process: `stat` (state, parent, CPU ticks, start ticks), `statm`,
    /// `status` with its user IDs (and thread count, given `threads`), its
    /// `exe`, its arguments, and the children its main thread lists.
    func process(
        _ pid: pid_t, parent: pid_t, command: String, executable: String? = nil, arguments: [String] = [],
        state: Character = "S", cpuTicks: UInt64 = 0, start: UInt64 = 100, residentPages: UInt64 = 256,
        uid: uid_t = 1000, children: [pid_t] = [], threads: Int? = nil
    ) throws {
        var fields = [String](repeating: "0", count: 50)
        fields[0] = String(state)
        fields[1] = String(parent)
        fields[11] = String(cpuTicks)
        fields[19] = String(start)
        try write("\(pid)/stat", "\(pid) (\(command)) " + fields.joined(separator: " ") + "\n")
        try write("\(pid)/statm", "1000 \(residentPages) 5 1 0 100 0\n")
        try write("\(pid)/status", "Name:\t\(command)\nUid:\t\(uid)\t\(uid)\t\(uid)\t\(uid)\n" + (threads.map { "Threads:\t\($0)\n" } ?? ""))
        try write("\(pid)/task/\(pid)/children", children.map(String.init).joined(separator: " "))
        if let executable { try link("\(pid)/exe", to: executable) }
        try write("\(pid)/cmdline", arguments.map { $0 + "\0" }.joined())
    }

    /// Descriptor `fd` of `pid` holds socket `inode`.
    func socket(_ pid: pid_t, fd: Int, inode: UInt64) throws {
        try link("\(pid)/fd/\(fd)", to: "socket:[\(inode)]")
    }

    /// The TCP tables, each line `(inode, port, state)`.
    func tcp(_ v4: [(UInt64, Int, String)], v6: [(UInt64, Int, String)] = []) throws {
        let header = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"
        func lines(_ rows: [(UInt64, Int, String)], address: String) -> String {
            rows.enumerated().map { index, row in
                "   \(index): \(address):\(String(format: "%04X", row.1)) \(address):0000 \(row.2) 00000000:00000000 00:00000000 00000000  1000        0 \(row.0) 1 0000000000000000 100 0 0 10 0\n"
            }.joined()
        }
        try write("net/tcp", header + lines(v4, address: "0100007F"))
        try write("net/tcp6", header + lines(v6, address: "00000000000000000000000000000000"))
    }
}

/// Whether GTK could open a display for this test process, as in the other
/// panels' suites: never the desktop's, and skipped, not failed, without one
/// (`GtkTestDisplay` in `Tests/GtkTestSupport`, which also has the main-loop
/// drain and `waitUntil`).
enum TestDisplay {
    static let isAvailable: Bool = GtkTestDisplay.namesPrivateDisplay && GtkTestDisplay.open(adwaita: true)

    static func check() -> Bool { isAvailable }
}

func labelText(_ label: UnsafeMutablePointer<GtkWidget>) -> String {
    gtk_label_get_text(terminal_gtk_label(label)).map { String(cString: $0) } ?? ""
}

/// The texts of the labels under `root` that are showing: visible, in a
/// subtree that is visible all the way up to `root`. Not
/// `gtk_widget_is_visible`, which also asks the window, and the tests'
/// windows are never shown.
func shownTexts(under root: UnsafeMutablePointer<GtkWidget>) -> [String] {
    var texts: [String] = []
    var child = gtk_widget_get_first_child(root)
    while let current = child {
        if gtk_widget_get_visible(current) != 0 {
            if g_type_check_instance_is_a(UnsafeMutableRawPointer(current).assumingMemoryBound(to: GTypeInstance.self), gtk_label_get_type()) != 0 {
                texts.append(labelText(current))
            }
            texts += shownTexts(under: current)
        }
        child = gtk_widget_get_next_sibling(current)
    }
    return texts
}
