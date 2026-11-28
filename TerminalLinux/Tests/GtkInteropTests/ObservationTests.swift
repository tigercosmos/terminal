//
//  ObservationTests.swift
//  TerminalLinux
//

import CGtk
import GtkTestSupport
import Testing
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

@testable import GtkInterop

@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct ObservationTests {
    final class Model: ObservableObject {
        @Published var title = "a"
        @Published var count = 0
    }

    @Test func aBurstOfChangesRendersOnceWithTheFinalValues() {
        let model = Model()
        let owner = owned(gtk_label_new("")!)
        defer { g_object_unref(owner) }
        let renders = Log<String>()
        model.observe(owner: owner) { [weak model] in
            renders.append("\(model?.title ?? "-")\(model?.count ?? -1)")
        }
        #expect(renders.entries == ["a0"], "renders once at once")

        model.title = "b"
        model.count = 1
        model.count = 2
        #expect(renders.entries.count == 1, "nothing until the main loop turns")

        drainMainLoop()
        #expect(renders.entries == ["a0", "b2"])
        drainMainLoop()
        #expect(renders.entries.count == 2, "one render per burst")

        model.count = 3
        drainMainLoop()
        #expect(renders.entries == ["a0", "b2", "b3"])
    }

    /// Two models one view shows: a turn that changes both renders once, as
    /// the model's change, and the other's change alone says so.
    @Test func observingAlongsideRendersOncePerTurnForBoth() {
        let model = Model()
        let other = Model()
        let owner = owned(gtk_label_new("")!)
        defer { g_object_unref(owner) }
        let renders = Log<ObservedChange>()
        model.observe(alongside: other, owner: owner) { renders.append($0) }
        #expect(renders.entries == [.model], "renders once at once")

        other.count = 1
        model.count = 1
        other.count = 2
        drainMainLoop()
        #expect(renders.entries == [.model, .model])

        other.count = 3
        drainMainLoop()
        #expect(renders.entries == [.model, .model, .otherOnly])

        model.title = "b"
        drainMainLoop()
        #expect(renders.entries == [.model, .model, .otherOnly, .model])

        g_object_run_dispose(terminal_gtk_object(owner))
        other.count = 4
        model.count = 4
        drainMainLoop()
        #expect(renders.entries.count == 4, "ends with the owner, for both")
    }

    @Test func observingEndsWhenTheOwnerIsFinalized() {
        let model = Model()
        let renders = Log<Void>()
        do {
            let owner = owned(gtk_label_new("")!)
            model.observe(owner: owner) { renders.append(()) }
            model.count = 1
            g_object_unref(owner)
        }
        // The change before finalizing had a render pending; it is dropped.
        drainMainLoop()
        model.count = 2
        drainMainLoop()
        #expect(renders.entries.count == 1)
    }

    /// Destroy (dispose) ends it too, even while something still holds the
    /// widget.
    @Test func observingEndsWhenTheOwnerIsDestroyed() {
        let model = Model()
        let owner = owned(gtk_label_new("")!)
        defer { g_object_unref(owner) }
        let renders = Log<Void>()
        model.observe(owner: owner) { renders.append(()) }

        g_object_run_dispose(terminal_gtk_object(owner))
        model.count = 1
        drainMainLoop()
        #expect(renders.entries.count == 1)
    }

    @Test func bindAppliesDistinctValuesAtOnce() {
        let model = Model()
        let owner = owned(gtk_label_new("")!)
        let values = Log<String>()
        model.$title.bind(owner: owner) { values.append($0) }
        #expect(values.entries == ["a"])

        model.title = "a"
        model.title = "b"
        #expect(values.entries == ["a", "b"], "synchronous, without repeats")

        g_object_unref(owner)
        model.title = "c"
        #expect(values.entries == ["a", "b"])
    }
}
