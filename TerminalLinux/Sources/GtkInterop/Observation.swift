//
//  Observation.swift
//  TerminalLinux
//

import CGtk
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

// Widgets kept in step with TerminalCore's `ObservableObject` models, the job
// SwiftUI's `@ObservedObject` does on macOS.
//
// A subscription is owned by its widget: it ends when the widget is destroyed
// (`GtkWidget::destroy`, run at dispose) or finalized, whichever comes first.
// So a panel never cancels anything by hand, and a model that outlives the
// panel — every TerminalCore model outlives some panel — never calls into a
// widget that is gone.
//
// Threading: main actor. The models publish on the main actor, and the
// deferred renders run from the GLib main loop on the main thread.

extension ObservableObject where ObjectWillChangePublisher == ObservableObjectPublisher {
    /// Calls `render` now, then once more after each burst of changes, for
    /// as long as `owner` lives.
    ///
    /// `objectWillChange` fires *before* a property changes, so rendering
    /// inside it would read the old value; and one model operation usually
    /// changes several properties. The render is therefore deferred to an
    /// idle source and coalesced: any number of changes in one main-loop turn
    /// produce one render, after all of them. The idle runs at
    /// `G_PRIORITY_HIGH_IDLE`, ahead of GTK's layout and paint, so the change
    /// reaches the screen in the frame it was made for.
    ///
    /// `render` is owned by the subscription; capture a controller
    /// `[weak self]`. A render that itself changes the model schedules
    /// another.
    public func observe(owner: UnsafeMutablePointer<GtkWidget>, _ render: @escaping @MainActor () -> Void) {
        let coalescer = CoalescedRender { _ in render() }
        let subscription = objectWillChange.sink { [weak coalescer] _ in
            MainActor.assumeIsolated { coalescer?.schedule(.model) }
        }
        ObservationBag.of(owner).add(Observation(subscription, coalescer))
        render()
    }

    /// `observe`, for a view of this model and of `other`, which changes on
    /// its own: one render per burst of changes to either, told whether this
    /// model was among them. One operation often changes both — an agent's
    /// transition also changes its session — and two observers would render
    /// the view twice in that turn. A view whose full render covers what
    /// `other` drives does the full one on `.model` and only the part `other`
    /// drives on `.otherOnly`.
    ///
    /// The first render, made at once, is `.model`.
    public func observe<Other: ObservableObject>(
        alongside other: Other, owner: UnsafeMutablePointer<GtkWidget>,
        _ render: @escaping @MainActor (ObservedChange) -> Void
    ) where Other.ObjectWillChangePublisher == ObservableObjectPublisher {
        let coalescer = CoalescedRender(render)
        let own = objectWillChange.sink { [weak coalescer] _ in
            MainActor.assumeIsolated { coalescer?.schedule(.model) }
        }
        let others = other.objectWillChange.sink { [weak coalescer] _ in
            MainActor.assumeIsolated { coalescer?.schedule(.otherOnly) }
        }
        let subscription = AnyCancellable {
            own.cancel()
            others.cancel()
        }
        ObservationBag.of(owner).add(Observation(subscription, coalescer))
        render(.model)
    }
}

/// What an `observe(alongside:)` render is for.
public enum ObservedChange: Sendable {
    /// The observed model changed, perhaps the other one too.
    case model
    /// Only the other one did.
    case otherOnly
}

extension Published.Publisher where Value: Equatable {
    /// Calls `apply` with the current value now, then with each new value
    /// that differs from the last one, for as long as `owner` lives.
    ///
    /// Unlike `observe`, this is synchronous: a `@Published` publisher hands
    /// over the new value itself, so there is nothing stale to read and
    /// nothing to coalesce. Use it for one property that drives one widget —
    /// a label, a revealer, a badge — and `observe` for a view of several.
    ///
    /// `apply` is owned by the subscription; capture a controller
    /// `[weak self]`.
    public func bind(owner: UnsafeMutablePointer<GtkWidget>, _ apply: @escaping @MainActor (Value) -> Void) {
        let subscription = removeDuplicates().sink { value in
            MainActor.assumeIsolated { apply(value) }
        }
        ObservationBag.of(owner).add(Observation(subscription, nil))
    }
}

/// One `observe` or `bind`: the Combine subscription and, for `observe`, its
/// pending render.
private final class Observation {
    private var subscription: AnyCancellable?
    private let coalescer: CoalescedRender?

    init(_ subscription: AnyCancellable, _ coalescer: CoalescedRender?) {
        self.subscription = subscription
        self.coalescer = coalescer
    }

    func end() {
        subscription?.cancel()
        subscription = nil
        coalescer?.cancel()
    }
}

/// Every observation a widget owns, attached to it with `Ownership`.
private final class ObservationBag {
    private var observations: [Observation] = []

    /// The bag `widget` owns, made on first use.
    static func of(_ widget: UnsafeMutablePointer<GtkWidget>) -> ObservationBag {
        if let bag = Ownership.controller(of: widget, as: ObservationBag.self) { return bag }
        let bag = ObservationBag()
        Ownership.attach(bag, to: widget)
        // qdata goes only at finalize, but a destroyed widget can be kept
        // alive by a stray reference; end the observations at destroy, when
        // the widget leaves the UI for good.
        GObjectSignal.connect(widget, "destroy") { [weak bag] in bag?.endAll() }
        return bag
    }

    func add(_ observation: Observation) {
        observations.append(observation)
    }

    func endAll() {
        let ending = observations
        observations = []
        for observation in ending { observation.end() }
    }

    deinit {
        // Main actor in practice: qdata is released where the widget's last
        // reference goes. The subscriptions cancel themselves as they are
        // released; the pending idle sources need removing.
        MainActor.assumeIsolated { endAll() }
    }
}

/// At most one pending render: `schedule` adds an idle source unless one is
/// already waiting, and remembers whether the observed model itself was
/// among the changes it stands for.
private final class CoalescedRender {
    private let render: @MainActor (ObservedChange) -> Void
    // The source holds it weakly, so a pending render never keeps a finished
    // observation alive; `cancel` removes it anyway.
    private let idle = GLibIdle(priority: G_PRIORITY_HIGH_IDLE)
    private var pending: ObservedChange?

    init(_ render: @escaping @MainActor (ObservedChange) -> Void) {
        self.render = render
    }

    func schedule(_ change: ObservedChange) {
        pending = pending == .model ? .model : change
        // Weakly: the idle keeps its action, and this keeps the idle.
        idle.schedule { [weak self] in self?.run() }
    }

    private func run() {
        // Taken before rendering, so a render that changes the model
        // schedules the next one with that change alone.
        let change = pending ?? .model
        pending = nil
        render(change)
    }

    func cancel() {
        idle.cancel()
        pending = nil
    }
}
