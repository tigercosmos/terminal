//
//  GObjectFixtures.swift
//  TerminalLinux
//

import CGtk

/// A widget sunk into a full reference the test owns and unrefs, as a
/// parent would own it.
public func owned(_ widget: UnsafeMutablePointer<GtkWidget>) -> UnsafeMutablePointer<GtkWidget> {
    g_object_ref_sink(widget)
    return widget
}

/// Appends from inside signal closures, which cannot capture a local `var`
/// and outlive it cleanly.
public final class Log<Entry> {
    public var entries: [Entry] = []

    public init() {}

    public func append(_ entry: Entry) {
        entries.append(entry)
    }
}

/// Whether a GObject has been finalized, through a GLib weak pointer.
public final class FinalizationWatch {
    private let location = UnsafeMutablePointer<gpointer?>.allocate(capacity: 1)

    public init(_ object: gpointer) {
        location.initialize(to: object)
        g_object_add_weak_pointer(terminal_gtk_object(object), location)
    }

    deinit {
        if let object = location.pointee {
            g_object_remove_weak_pointer(terminal_gtk_object(object), location)
        }
        location.deallocate()
    }

    public var isFinalized: Bool { location.pointee == nil }
}
