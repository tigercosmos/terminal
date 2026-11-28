//
//  OwnershipTests.swift
//  TerminalLinux
//

import CGtk
import GtkTestSupport
import Testing

@testable import GtkInterop

@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct OwnershipTests {
    final class Controller {}
    final class OtherController {}

    @Test func controllerIsReleasedWhenItsWidgetIsFinalized() {
        let widget = owned(gtk_label_new("x")!)
        weak var controller: Controller?
        do {
            let made = Controller()
            controller = made
            Ownership.attach(made, to: widget)
        }
        #expect(controller != nil, "the widget keeps it")
        #expect(Ownership.controller(of: widget, as: Controller.self) === controller)

        g_object_unref(widget)
        #expect(controller == nil)
    }

    @Test func lookupIsPerClassAndReattachingReplaces() {
        let widget = owned(gtk_label_new("x")!)
        defer { g_object_unref(widget) }
        weak var first: Controller?
        do {
            let made = Controller()
            first = made
            Ownership.attach(made, to: widget)
            Ownership.attach(OtherController(), to: widget)
        }
        #expect(Ownership.controller(of: widget, as: OtherController.self) != nil)
        #expect(Ownership.controller(of: widget, as: Controller.self) === first)

        Ownership.attach(Controller(), to: widget)
        #expect(first == nil, "the replaced controller is released")
        #expect(Ownership.controller(of: widget, as: Controller.self) != nil)

        Ownership.detach(Controller.self, from: widget)
        #expect(Ownership.controller(of: widget, as: Controller.self) == nil)
        #expect(Ownership.controller(of: widget, as: OtherController.self) != nil)
    }

    // MARK: - Container

    final class FixedLayout: ContainerLayout {
        var allocations: [[Int32]] = []

        func allocate(_ container: UnsafeMutablePointer<GtkWidget>, width: Int32, height: Int32, baseline: Int32) {
            allocations.append([width, height])
            // Side by side, halves.
            for (index, child) in Container.children(of: container).enumerated() {
                var allocation = GtkAllocation(x: Int32(index) * width / 2, y: 0, width: width / 2, height: height)
                gtk_widget_size_allocate(child, &allocation, -1)
            }
        }
    }

    @Test func containerAsksItsLayoutAndUnparentsChildrenOnDispose() {
        weak var layout: FixedLayout?
        let container: UnsafeMutablePointer<GtkWidget>
        do {
            let made = FixedLayout()
            layout = made
            container = owned(Container.make(layout: made))
        }
        let left = owned(gtk_label_new("left")!)
        let right = owned(gtk_label_new("right")!)
        Container.append(left, to: container)
        Container.append(right, to: container)
        #expect(Container.children(of: container) == [left, right])

        var minimum: Int32 = 0
        var natural: Int32 = 0
        gtk_widget_measure(container, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, &natural, nil, nil)
        #expect(minimum > 0, "the default measure is the children's")
        gtk_widget_measure(container, GTK_ORIENTATION_VERTICAL, -1, &minimum, &natural, nil, nil)
        gtk_widget_size_allocate(container, [GtkAllocation(x: 0, y: 0, width: 400, height: 300)], -1)
        #expect(layout?.allocations == [[400, 300]])
        #expect(gtk_widget_get_width(right) == 200)

        g_object_unref(container)
        #expect(layout == nil, "the layout goes with the container")
        #expect(gtk_widget_get_parent(left) == nil && gtk_widget_get_parent(right) == nil)
        g_object_unref(left)
        g_object_unref(right)
    }

    @Test func containerWithoutALayoutGivesEveryChildTheWholeArea() {
        let container = owned(Container.make())
        defer { g_object_unref(container) }
        let child = gtk_label_new("only")!
        gtk_widget_set_hexpand(child, 1)
        Container.append(child, to: container)
        #expect(gtk_widget_compute_expand(container, GTK_ORIENTATION_HORIZONTAL) != 0, "expands with a child")

        var minimum: Int32 = 0
        var natural: Int32 = 0
        gtk_widget_measure(container, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, &natural, nil, nil)
        gtk_widget_measure(container, GTK_ORIENTATION_VERTICAL, -1, &minimum, &natural, nil, nil)
        gtk_widget_size_allocate(container, [GtkAllocation(x: 0, y: 0, width: 320, height: 90)], -1)
        #expect(gtk_widget_get_width(child) == 320 && gtk_widget_get_height(child) == 90)
    }
}
