//
//  ListStore.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport

/// A `GListModel` over a Swift array, for `GtkListView`, `GtkDropDown` and
/// anything else that takes a list model.
///
/// Each element sits in a `TerminalSwiftItem`, a GObject that holds one
/// retain on it. The `GListStore` holds the items, and whatever GTK object
/// takes the model — a selection model, a list view — holds the store. So an
/// element lives while any of them still lists it: dropping the `ListStore`
/// does not pull rows out from under a list view still showing them, and
/// clearing it releases every element the view no longer has.
///
/// Mutate only through `update(_:id:isUnchanged:)`: it keeps `elements` and
/// the store in step, and turns a whole new array into the smallest change
/// one splice can express. That matters for the panels that rebuild their
/// array on every refresh — a git status poll, a file tree rescan — where
/// replacing everything would rebind every row and lose the scroll position,
/// hover and keyboard focus.
///
/// Threading: main actor.
public final class ListStore<Element: AnyObject> {
    /// The `GListStore`, as the `GListModel` GTK's list widgets take. This
    /// object holds one reference, dropped in `deinit`; take another
    /// (`g_object_ref`) before handing it to a call documented as
    /// transfer full, such as `gtk_single_selection_new`.
    public let model: OpaquePointer

    /// The elements, in the store's order.
    public private(set) var elements: [Element]

    public init(_ elements: [Element] = []) {
        // Non-nil: GLib aborts rather than fail an allocation.
        let store = g_list_store_new(terminal_swift_item_get_type())!
        model = terminal_g_list_model(UnsafeMutableRawPointer(store))
        self.elements = []
        splice(at: 0, removing: 0, inserting: elements[...])
        self.elements = elements
    }

    deinit {
        g_object_unref(UnsafeMutableRawPointer(model))
    }

    public var count: Int { elements.count }

    public subscript(position: UInt32) -> Element {
        elements[Int(position)]
    }

    /// The element behind `item`, an item from this store's model or from a
    /// selection model over it — what `gtk_list_item_get_item` returns. Nil
    /// for anything that is not one of this store's items.
    public static func element(of item: gpointer?) -> Element? {
        guard let item, let payload = terminal_swift_item_get_payload(item) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(payload).takeUnretainedValue() as? Element
    }

    /// Replaces the contents with `new`, emitting at most one
    /// `items-changed`.
    ///
    /// The common prefix and suffix are kept, and only what lies between them
    /// is spliced. An element is kept when its `id` matches the element at
    /// the same place and `isUnchanged` says its content is the same — by
    /// default, when it is the very same object.
    ///
    /// A kept element keeps its *original object*: when `new` holds a
    /// different but unchanged one in its place, that object is dropped and
    /// `elements` goes on holding the one already there. The row bound to
    /// an element is never rebound for an unchanged one, so the object its
    /// `unbind` later receives must be the object `bind` was given — a
    /// replacement swapped in behind the row would reach `unbind` without
    /// ever having been bound. So `isUnchanged` must mean that nothing the
    /// rows show or hold differs; anything else is a change, and its row is
    /// spliced and rebound.
    ///
    /// Elements are matched by position, never searched for by `id`, so
    /// duplicate IDs are handled the same way as any others: each is kept
    /// or replaced at its own place, and no two swap.
    ///
    /// One splice is the price of the minimal change: a move between the
    /// ends, or edits at both ends, re-splices everything in between. The
    /// panels' refreshes are dominated by small edits in one place, which
    /// this keeps to exactly that place.
    public func update<ID: Equatable>(
        _ new: [Element], id: (Element) -> ID,
        isUnchanged: (Element, Element) -> Bool = { $0 === $1 }
    ) {
        let old = elements
        let shorter = min(old.count, new.count)
        func same(_ oldIndex: Int, _ newIndex: Int) -> Bool {
            id(old[oldIndex]) == id(new[newIndex]) && isUnchanged(old[oldIndex], new[newIndex])
        }

        var prefix = 0
        while prefix < shorter, same(prefix, prefix) { prefix += 1 }
        var suffix = 0
        while suffix < shorter - prefix, same(old.count - 1 - suffix, new.count - 1 - suffix) { suffix += 1 }

        // Updated first: `items-changed` handlers run inside the splice and
        // may read `elements`, which must already agree with the store —
        // kept rows with the objects already behind them.
        let inserted = new[prefix..<(new.count - suffix)]
        elements = Array(old[..<prefix]) + inserted + old[(old.count - suffix)...]
        let removed = old.count - prefix - suffix
        guard removed > 0 || !inserted.isEmpty else { return }
        splice(at: prefix, removing: removed, inserting: inserted)
    }

    /// Removes every element, in one `items-changed`.
    public func removeAll() {
        update([], id: { ObjectIdentifier($0) })
    }

    private func splice(at position: Int, removing removed: Int, inserting inserted: ArraySlice<Element>) {
        var items: [gpointer?] = inserted.map { element in
            UnsafeMutableRawPointer(
                terminal_swift_item_new(Unmanaged.passRetained(element).toOpaque(), releaseListElement)
            )
        }
        items.withUnsafeMutableBufferPointer { buffer in
            g_list_store_splice(
                terminal_g_list_store(UnsafeMutableRawPointer(model)), guint(position), guint(removed),
                buffer.baseAddress, guint(buffer.count)
            )
        }
        // The store took its own references.
        for item in items { g_object_unref(item) }
    }
}

extension ListStore where Element: Identifiable {
    /// `update(_:id:isUnchanged:)` by the elements' own identity.
    public func update(_ new: [Element], isUnchanged: (Element, Element) -> Bool = { $0 === $1 }) {
        update(new, id: \.id, isUnchanged: isUnchanged)
    }
}

/// The item's release: gives back the retain the store's splice took.
private nonisolated func releaseListElement(_ payload: gpointer?) {
    guard let payload else { return }
    Unmanaged<AnyObject>.fromOpaque(payload).release()
}

// MARK: - List views

/// How a list view's rows can be selected.
public enum SelectionMode {
    /// Rows activate but never stay selected: a file tree, a menu-like list.
    case none
    /// At most one row, which only the user or `ListView.select` changes —
    /// GTK's default of selecting the first row on its own is turned off, so
    /// the model stays the one deciding what is selected.
    case single
    case multiple
}

/// `GtkListView`s over a `ListStore`.
public enum ListView {
    /// A list view showing `store`, with a Swift `Row` object behind each
    /// row widget. Floating, like any new widget; put it in a
    /// `Widgets.scrolled` window, which is what gives a list view scrolling.
    ///
    /// - `setup` makes a row; `root` gives the widget GTK shows for it. GTK
    ///   recycles rows, so setup runs a screenful of times, not once per
    ///   element — and in 4.6 only once the list is inside a window, since a
    ///   row calls the factory when it is rooted.
    /// - `bind` shows an element in a recycled row; `unbind`, when given,
    ///   undoes anything bind connected.
    /// - `activate` runs on double-click or Return (or single click with
    ///   `singleClickActivate`).
    ///
    /// Ownership: the row widget owns its `Row` (`Ownership.attach`), so rows
    /// are released with their widgets. The view holds the store's model,
    /// not the `ListStore`. The closures are owned by the view's factory and
    /// signal connections: capture a controller `[weak self]`.
    public static func make<Element: AnyObject, Row: AnyObject>(
        _ store: ListStore<Element>,
        selection: SelectionMode = .none,
        singleClickActivate: Bool = false,
        setup: @escaping @MainActor () -> Row,
        root: @escaping @MainActor (Row) -> UnsafeMutablePointer<GtkWidget>,
        bind: @escaping @MainActor (Row, Element) -> Void,
        unbind: (@MainActor (Row, Element) -> Void)? = nil,
        activate: (@MainActor (Element) -> Void)? = nil
    ) -> UnsafeMutablePointer<GtkWidget> {
        let factory = gtk_signal_list_item_factory_new()!
        let factoryInstance = UnsafeMutableRawPointer(factory)
        GObjectSignal.onObject(factoryInstance, "setup") { listItem in
            guard let listItem else { return }
            let row = setup()
            let widget = root(row)
            gtk_list_item_set_child(terminal_gtk_list_item(listItem), widget)
            Ownership.attach(row, to: widget)
        }
        GObjectSignal.onObject(factoryInstance, "bind") { listItem in
            guard let bound = rowAndElement(listItem, Row.self, Element.self) else { return }
            bind(bound.row, bound.element)
        }
        if let unbind {
            GObjectSignal.onObject(factoryInstance, "unbind") { listItem in
                guard let bound = rowAndElement(listItem, Row.self, Element.self) else { return }
                unbind(bound.row, bound.element)
            }
        }

        // Both constructors take over the reference they are given.
        let listModel = terminal_g_list_model(g_object_ref(UnsafeMutableRawPointer(store.model)))
        let selectionModel: OpaquePointer
        switch selection {
        case .none:
            selectionModel = terminal_gtk_selection_model(UnsafeMutableRawPointer(gtk_no_selection_new(listModel)))
        case .single:
            let single = gtk_single_selection_new(listModel)!
            gtk_single_selection_set_autoselect(single, 0)
            gtk_single_selection_set_can_unselect(single, 1)
            // Autoselect already picked the first row during construction;
            // turning it off does not undo that.
            gtk_single_selection_set_selected(single, guint(GTK_INVALID_LIST_POSITION))
            selectionModel = terminal_gtk_selection_model(UnsafeMutableRawPointer(single))
        case .multiple:
            selectionModel = terminal_gtk_selection_model(UnsafeMutableRawPointer(gtk_multi_selection_new(listModel)))
        }
        let list = gtk_list_view_new(selectionModel, factory)!
        gtk_list_view_set_single_click_activate(terminal_gtk_list_view(list), singleClickActivate ? 1 : 0)

        if let activate {
            GObjectSignal.onIndex(list, "activate") { position in
                guard let element = element(of: list, at: position, as: Element.self) else { return }
                activate(element)
            }
        }
        return list
    }

    /// The element at `position` in the list view `list` made, nil when
    /// out of range.
    public static func element<Element: AnyObject>(
        of list: UnsafeMutablePointer<GtkWidget>, at position: UInt32, as _: Element.Type
    ) -> Element? {
        guard let model = gtk_list_view_get_model(terminal_gtk_list_view(list)),
              let item = g_list_model_get_item(terminal_g_list_model(UnsafeMutableRawPointer(model)), position)
        else { return nil }
        defer { g_object_unref(item) }
        return ListStore<Element>.element(of: item)
    }

    /// Scrolls `list` so the row at `position` is visible. Returns false when
    /// the list did not accept the request.
    ///
    /// GTK 4.6 has no `gtk_list_view_scroll_to` (4.12). It does install the
    /// class action `list.scroll-to-item`, parameter `u` — the tests check
    /// both — which is what keyboard navigation uses internally. It brings the
    /// row into view by the shortest scroll; it neither focuses nor selects.
    @discardableResult
    public static func scrollTo(_ list: UnsafeMutablePointer<GtkWidget>, position: UInt32) -> Bool {
        gtk_widget_activate_action_variant(list, "list.scroll-to-item", g_variant_new_uint32(position)) != 0
    }

    /// The selected positions, in order.
    public static func selectedPositions(of list: UnsafeMutablePointer<GtkWidget>) -> [UInt32] {
        guard let model = gtk_list_view_get_model(terminal_gtk_list_view(list)),
              let selection = gtk_selection_model_get_selection(model)
        else { return [] }
        defer { gtk_bitset_unref(selection) }
        var positions: [UInt32] = []
        var iterator = GtkBitsetIter()
        var position: guint = 0
        var found = gtk_bitset_iter_init_first(&iterator, selection, &position)
        while found != 0 {
            positions.append(position)
            found = gtk_bitset_iter_next(&iterator, &position)
        }
        return positions
    }

    /// Selects only the row at `position`, or clears the selection for nil.
    /// Emits `selection-changed` like a click would.
    public static func select(_ list: UnsafeMutablePointer<GtkWidget>, position: UInt32?) {
        guard let model = gtk_list_view_get_model(terminal_gtk_list_view(list)) else { return }
        if let position {
            gtk_selection_model_select_item(model, position, 1)
            return
        }
        // Row by row: `GtkSingleSelection` in 4.6 implements only
        // `unselect_item`, so `unselect_all` does nothing on it.
        for selected in selectedPositions(of: list) {
            gtk_selection_model_unselect_item(model, selected)
        }
    }

    /// Runs `handler` when the selection changes, whoever changed it.
    @discardableResult
    public static func onSelectionChanged(
        _ list: UnsafeMutablePointer<GtkWidget>, _ handler: @escaping @MainActor () -> Void
    ) -> gulong {
        guard let model = gtk_list_view_get_model(terminal_gtk_list_view(list)) else { return 0 }
        return GObjectSignal.onRange(UnsafeMutableRawPointer(model), "selection-changed") { _, _ in handler() }
    }

    private static func rowAndElement<Element: AnyObject, Row: AnyObject>(
        _ listItem: gpointer?, _: Row.Type, _: Element.Type
    ) -> (row: Row, element: Element)? {
        guard let listItem else { return nil }
        let item = terminal_gtk_list_item(listItem)
        guard let child = gtk_list_item_get_child(item),
              let row = Ownership.controller(of: child, as: Row.self),
              let element = ListStore<Element>.element(of: gtk_list_item_get_item(item))
        else { return nil }
        return (row, element)
    }
}
