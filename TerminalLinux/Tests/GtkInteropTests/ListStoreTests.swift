//
//  ListStoreTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import GtkTestSupport
import Testing

@testable import GtkInterop

@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct ListStoreTests {
    /// A row object, as a panel's row controller would be.
    final class LabelRow {
        let label = gtk_label_new("")!
    }

    final class Entry {
        let id: String
        let text: String

        init(_ id: String, _ text: String) {
            self.id = id
            self.text = text
        }
    }

    @Test func clearingReleasesEveryElement() {
        let store = ListStore<Tracked>()
        weak var first: Tracked?
        weak var second: Tracked?
        do {
            let elements = [Tracked("a"), Tracked("b")]
            first = elements[0]
            second = elements[1]
            store.update(elements, id: \.name)
        }
        #expect(first != nil && second != nil)
        #expect(g_list_model_get_n_items(store.model) == 2)

        store.removeAll()
        #expect(first == nil && second == nil)
        #expect(g_list_model_get_n_items(store.model) == 0)
    }

    /// The list view holds the model, not the `ListStore`: dropping the
    /// store keeps the rows' elements, and finalizing the view frees them.
    @Test func elementsLiveAsLongAsTheModelIsHeld() {
        weak var element: Tracked?
        let list: UnsafeMutablePointer<GtkWidget>
        do {
            let store = ListStore([Tracked("a")])
            element = store.elements.first
            list = owned(makeList(store))
        }
        #expect(element != nil)

        g_object_unref(list)
        #expect(element == nil)
    }

    @Test func finalizingTheStoreReleasesElements() {
        weak var element: Tracked?
        do {
            let store = ListStore([Tracked("a")])
            element = store.elements.first
        }
        #expect(element == nil)
    }

    @Test func updateSplicesOnlyWhatChanged() {
        let (a, b, c, d, e, x, y) = (
            Tracked("a"), Tracked("b"), Tracked("c"), Tracked("d"), Tracked("e"), Tracked("x"), Tracked("y")
        )
        let store = ListStore([a, b, c, d])
        let changes = Log<[UInt32]>()
        GObjectSignal.onItemsChanged(UnsafeMutableRawPointer(store.model)) { position, removed, added in
            changes.append([position, removed, added])
        }

        store.update([a, b, x, c, d], id: \.name)
        #expect(changes.entries == [[2, 0, 1]])

        store.update([a, b, x, c, d], id: \.name)
        #expect(changes.entries.count == 1, "an identical update emits nothing")

        store.update([a, x, c, d], id: \.name)
        #expect(changes.entries.last == [1, 1, 0])

        store.update([a, y, c, d], id: \.name)
        #expect(changes.entries.last == [1, 1, 1])

        store.update([a, y, c, d, e], id: \.name)
        #expect(changes.entries.last == [4, 0, 1])

        store.update([e], id: \.name)
        #expect(changes.entries.last == [0, 4, 0])
        #expect(changes.entries.count == 5, "one emission per update that changes anything")
        #expect(names(in: store) == ["e"])
        #expect(store.elements.map(\.name) == ["e"])
    }

    /// The model and `elements` agree at every step, including inside the
    /// `items-changed` emission.
    @Test func modelMatchesElementsDuringTheSplice() {
        let store = ListStore([Tracked("a"), Tracked("b")])
        let seen = Log<Bool>()
        GObjectSignal.onItemsChanged(UnsafeMutableRawPointer(store.model)) { _, _, _ in
            seen.append(names(in: store) == store.elements.map(\.name))
        }
        store.update([Tracked("z"), store.elements[1], Tracked("c")], id: \.name)
        #expect(seen.entries == [true])
        #expect(names(in: store) == ["z", "b", "c"])
    }

    /// An equal but new object keeps its row without a rebind, so the row
    /// keeps the object it was bound with: the replacement is dropped, and
    /// the original stays in `elements` and in the model.
    @Test func anUnchangedReplacementKeepsTheOriginalObject() {
        let original = Entry("1", "one")
        let store = ListStore([original, Entry("2", "two")])
        let changes = Log<[UInt32]>()
        GObjectSignal.onItemsChanged(UnsafeMutableRawPointer(store.model)) { position, removed, added in
            changes.append([position, removed, added])
        }
        let unchanged: (Entry, Entry) -> Bool = { $0.text == $1.text }
        weak var replacement: Entry?

        do {
            let equal = Entry("1", "one")
            replacement = equal
            store.update([equal, store.elements[1]], id: \.id, isUnchanged: unchanged)
        }
        #expect(changes.entries.isEmpty)
        #expect(replacement == nil, "the replacement is not held")
        #expect(store.elements[0] === original)
        let item = g_list_model_get_item(store.model, 0)!
        #expect(ListStore<Entry>.element(of: item) === original)
        g_object_unref(item)

        // A changed one is spliced in, at its own place.
        let changed = Entry("2", "TWO")
        store.update([Entry("1", "one"), changed], id: \.id, isUnchanged: unchanged)
        #expect(changes.entries == [[1, 1, 1]])
        #expect(store.elements[0] === original && store.elements[1] === changed)
    }

    /// Equal duplicate IDs are matched by place: each row keeps its own
    /// object, and none takes another's.
    @Test func duplicateIDsKeepTheirOwnObjects() {
        let (first, second, third) = (Entry("x", "a"), Entry("x", "a"), Entry("x", "b"))
        let store = ListStore([first, second, third])
        let unchanged: (Entry, Entry) -> Bool = { $0.text == $1.text }

        store.update([Entry("x", "a"), Entry("x", "a"), Entry("x", "b")], id: \.id, isUnchanged: unchanged)
        #expect(store.elements[0] === first && store.elements[1] === second && store.elements[2] === third)

        // The two equal ones in the other order: still no swap.
        store.update([second, first, third], id: \.id, isUnchanged: unchanged)
        #expect(store.elements[0] === first && store.elements[1] === second && store.elements[2] === third)
        for (position, expected) in [first, second, third].enumerated() {
            let item = g_list_model_get_item(store.model, UInt32(position))!
            #expect(ListStore<Entry>.element(of: item) === expected)
            g_object_unref(item)
        }

        // A changed one between them is replaced at its own place only.
        let changed = Entry("x", "c")
        store.update([Entry("x", "a"), changed, Entry("x", "b")], id: \.id, isUnchanged: unchanged)
        #expect(store.elements[0] === first && store.elements[1] === changed && store.elements[2] === third)
    }

    /// What a row's `unbind` receives is what its `bind` was given, through
    /// updates that replace rows' objects with equal ones: a row that
    /// subscribes to its element in bind must find the same one to leave.
    @Test func unbindReceivesTheObjectBindWasGiven() {
        let store = ListStore([Entry("1", "one"), Entry("2", "two")])
        let bound = Log<ObjectIdentifier>()
        let unbound = Log<ObjectIdentifier>()
        let list = ListView.make(
            store,
            setup: { LabelRow() },
            root: { $0.label },
            bind: { row, element in
                gtk_label_set_text(terminal_gtk_label(row.label), element.text)
                bound.append(ObjectIdentifier(element))
            },
            unbind: { _, element in unbound.append(ObjectIdentifier(element)) }
        )
        let window = gtk_window_new()!
        gtk_window_set_child(terminal_gtk_window(window), list)
        func layOut() {
            var minimum: Int32 = 0
            var natural: Int32 = 0
            gtk_widget_measure(list, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, &natural, nil, nil)
            gtk_widget_measure(list, GTK_ORIENTATION_VERTICAL, 200, &minimum, &natural, nil, nil)
            gtk_widget_size_allocate(list, [GtkAllocation(x: 0, y: 0, width: 200, height: 400)], -1)
        }
        layOut()
        #expect(bound.entries.count == 2)

        let unchanged: (Entry, Entry) -> Bool = { $0.text == $1.text }
        store.update([Entry("1", "one"), Entry("2", "two")], id: \.id, isUnchanged: unchanged)
        layOut()
        #expect(bound.entries.count == 2, "nothing rebound")
        store.removeAll()
        layOut()
        drainMainLoop()
        #expect(Set(unbound.entries) == Set(bound.entries), "every unbind has its bind's object")
        #expect(unbound.entries.count == 2)
        gtk_window_destroy(terminal_gtk_window(window))
    }

    /// `list.scroll-to-item` and `list.activate-item` are the private class
    /// actions 4.6 offers in place of `gtk_list_view_scroll_to`; both take a
    /// position (`u`).
    @Test func listViewActionsTakeAPosition() {
        let store = ListStore([Tracked("a"), Tracked("b"), Tracked("c")])
        let activated = Log<String>()
        let list = owned(makeList(store) { activated.append($0.name) })
        defer { g_object_unref(list) }

        for action in ["list.scroll-to-item", "list.activate-item"] {
            let type = terminal_widget_class_dup_action_parameter_type(list, action)
            #expect(type.map { String(cString: $0) } == "u", "\(action)")
            g_free(type)
        }
        #expect(ListView.scrollTo(list, position: 2))

        Widgets.activateAction(list, "list.activate-item", parameter: g_variant_new_uint32(1))
        #expect(activated.entries == ["b"])
        #expect(ListView.element(of: list, at: 2, as: Tracked.self)?.name == "c")
        #expect(ListView.element(of: list, at: 3, as: Tracked.self) == nil)
    }

    @Test func singleSelectionStartsEmptyAndFollowsSelect() {
        let store = ListStore([Tracked("a"), Tracked("b")])
        let list = owned(makeList(store, selection: .single))
        defer { g_object_unref(list) }
        let changes = Log<Void>()
        ListView.onSelectionChanged(list) { changes.append(()) }

        #expect(ListView.selectedPositions(of: list).isEmpty, "no autoselect")
        ListView.select(list, position: 1)
        #expect(ListView.selectedPositions(of: list) == [1])
        ListView.select(list, position: nil)
        #expect(ListView.selectedPositions(of: list).isEmpty)
        #expect(changes.entries.count == 2)
    }

    /// GTK 4.6 sets a row up only once the list is in a window (a row
    /// widget calls the factory from its `root`), so the list goes into one
    /// that is never presented. Allocating it then creates and binds rows:
    /// each row's Swift object is attached to its widget and found again at
    /// bind.
    @Test func rowsAreBoundThroughTheirWidgets() {
        let store = ListStore([Tracked("a"), Tracked("b")])
        let bound = Log<String>()
        weak var someRow: LabelRow?
        let list = ListView.make(
            store,
            setup: { LabelRow() },
            root: { $0.label },
            bind: { row, element in
                gtk_label_set_text(terminal_gtk_label(row.label), element.name)
                bound.append(element.name)
                someRow = row
            }
        )
        let window = gtk_window_new()!
        gtk_window_set_child(terminal_gtk_window(window), list)
        var minimum: Int32 = 0
        var natural: Int32 = 0
        gtk_widget_measure(list, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, &natural, nil, nil)
        gtk_widget_measure(list, GTK_ORIENTATION_VERTICAL, 200, &minimum, &natural, nil, nil)
        gtk_widget_size_allocate(list, [GtkAllocation(x: 0, y: 0, width: 200, height: 400)], -1)
        #expect(gtk_widget_get_mapped(window) == 0, "never shown")
        #expect(bound.entries.sorted() == ["a", "b"])
        #expect(someRow != nil)

        gtk_window_destroy(terminal_gtk_window(window))
        #expect(someRow == nil, "rows go with their widgets")
    }

    // MARK: - Helpers

    private func makeList(
        _ store: ListStore<Tracked>, selection: SelectionMode = .none,
        activate: (@MainActor (Tracked) -> Void)? = nil
    ) -> UnsafeMutablePointer<GtkWidget> {
        ListView.make(
            store, selection: selection,
            setup: { LabelRow() }, root: { $0.label },
            bind: { row, element in gtk_label_set_text(terminal_gtk_label(row.label), element.name) },
            activate: activate
        )
    }
}

/// The names in the store's `GListModel`, read back through GLib rather than
/// from `elements`.
@MainActor
private func names(in store: ListStore<Tracked>) -> [String] {
    (0..<g_list_model_get_n_items(store.model)).map { position in
        let item = g_list_model_get_item(store.model, position)!
        defer { g_object_unref(item) }
        return ListStore<Tracked>.element(of: item)?.name ?? "?"
    }
}
