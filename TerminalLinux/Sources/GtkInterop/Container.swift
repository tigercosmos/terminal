//
//  Container.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport

/// Where a `Container`'s children go: the split-pane grid places each pane at
/// the frame `PaneTree.geometry(in:gap:)` computes, which no stock GTK
/// container can express.
public protocol ContainerLayout: AnyObject {
    /// The container's minimum and natural size along `orientation`, given
    /// `forSize` (-1 when unconstrained) in the other. The default is the
    /// largest of the visible children's.
    func measure(
        _ container: UnsafeMutablePointer<GtkWidget>, orientation: GtkOrientation, forSize: Int32
    ) -> (minimum: Int32, natural: Int32)

    /// Gives every visible child its frame with `gtk_widget_size_allocate`,
    /// in the container's coordinates. Every child that should be drawn must
    /// be allocated, each time.
    func allocate(_ container: UnsafeMutablePointer<GtkWidget>, width: Int32, height: Int32, baseline: Int32)
}

extension ContainerLayout {
    public func measure(
        _ container: UnsafeMutablePointer<GtkWidget>, orientation: GtkOrientation, forSize: Int32
    ) -> (minimum: Int32, natural: Int32) {
        var result: (minimum: Int32, natural: Int32) = (0, 0)
        for child in Container.children(of: container) where gtk_widget_should_layout(child) != 0 {
            var minimum: Int32 = 0
            var natural: Int32 = 0
            gtk_widget_measure(child, orientation, forSize, &minimum, &natural, nil, nil)
            result = (max(result.minimum, minimum), max(result.natural, natural))
        }
        return result
    }
}

/// A plain widget that holds children and lets a Swift `ContainerLayout`
/// place them — `TerminalContainer` from `CGtkSupport`.
///
/// Ownership: the container owns its layout object, released when the
/// container is disposed, so the layout may be the panel's controller
/// itself. It also owns its children: `append` parents a child, `remove`
/// unparents it, and disposing the container unparents the rest.
///
/// Threading: main actor.
public enum Container {
    /// A new floating container laid out by `layout`.
    public static func make(layout: ContainerLayout) -> UnsafeMutablePointer<GtkWidget> {
        let box = Unmanaged.passRetained(LayoutBox(layout)).toOpaque()
        return terminal_container_new(containerMeasureThunk, containerAllocateThunk, box, releaseLayoutBox)
    }

    /// A new floating container that gives every child its whole area, one
    /// above the other in the order appended — a stack with no switching.
    public static func make() -> UnsafeMutablePointer<GtkWidget> {
        terminal_container_new(nil, nil, nil, nil)
    }

    /// Adds `child` after (above) the existing children.
    public static func append(_ child: UnsafeMutablePointer<GtkWidget>, to container: UnsafeMutablePointer<GtkWidget>) {
        gtk_widget_set_parent(child, container)
    }

    /// Takes `child` out. It is freed unless someone holds a reference — the
    /// pane's model holds one on each terminal pane, so a pane can move.
    public static func remove(_ child: UnsafeMutablePointer<GtkWidget>) {
        gtk_widget_unparent(child)
    }

    /// The children, first appended first.
    public static func children(of container: UnsafeMutablePointer<GtkWidget>) -> [UnsafeMutablePointer<GtkWidget>] {
        var children: [UnsafeMutablePointer<GtkWidget>] = []
        var child = gtk_widget_get_first_child(container)
        while let current = child {
            children.append(current)
            child = gtk_widget_get_next_sibling(current)
        }
        return children
    }
}

private final class LayoutBox {
    let layout: ContainerLayout

    init(_ layout: ContainerLayout) {
        self.layout = layout
    }
}

private nonisolated func containerMeasureThunk(
    _ container: UnsafeMutablePointer<GtkWidget>?, _ orientation: GtkOrientation, _ forSize: Int32,
    _ minimum: UnsafeMutablePointer<Int32>?, _ natural: UnsafeMutablePointer<Int32>?, _ data: gpointer?
) {
    // Out as integers: the C out-parameters are written here, outside the
    // isolated closure, since pointers are not Sendable.
    let size = MainActor.assumeIsolated {
        let layout = Unmanaged<LayoutBox>.fromOpaque(data!).takeUnretainedValue().layout
        let size = layout.measure(container!, orientation: orientation, forSize: forSize)
        return [size.minimum, size.natural]
    }
    minimum?.pointee = size[0]
    natural?.pointee = size[1]
}

private nonisolated func containerAllocateThunk(
    _ container: UnsafeMutablePointer<GtkWidget>?, _ width: Int32, _ height: Int32, _ baseline: Int32,
    _ data: gpointer?
) {
    MainActor.assumeIsolated {
        let layout = Unmanaged<LayoutBox>.fromOpaque(data!).takeUnretainedValue().layout
        layout.allocate(container!, width: width, height: height, baseline: baseline)
    }
}

private nonisolated func releaseLayoutBox(_ data: gpointer?) {
    guard let data else { return }
    Unmanaged<AnyObject>.fromOpaque(data).release()
}
