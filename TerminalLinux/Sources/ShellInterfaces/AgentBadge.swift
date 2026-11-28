//
//  AgentBadge.swift
//  TerminalLinux
//
//  The badge of terminal/AgentStatusBadge.swift at c8401e4, in GTK widgets
//  and CSS rather than Core Animation layers.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop

/// An agent's presence lamp, shown on pane headers, tabs' rows, project
/// rows and the Agents section — the macOS badge's two tiers:
/// - rings for the ambient states, kept quiet so a wall of running agents
///   never shouts: dotted while starting, a turning arc while working, a
///   thin closed ring at rest;
/// - a tinted capsule for blocked (a warning sign) and done (a check), the
///   only two that also post a notification, so chrome weight always means
///   "this wants you".
///
/// Shape, colour, motion, tooltip and accessible name all carry the state,
/// so it never depends on colour alone. The arc is a `GtkSpinner`, whose
/// turning is a CSS animation: GTK stops it when the desktop turns
/// animations off (`gtk-enable-animations`), leaving a still partial ring —
/// macOS's Reduce Motion rendering — and does not run it while unmapped.
///
/// Departures: no spring "pop" on entering blocked or done (GTK 4.6 has no
/// widget transforms to spring), and the tints are libadwaita's accent,
/// warning and success colours rather than the system blue, orange and
/// green, so the badge follows the desktop's light and dark styles.
///
/// Ownership: whoever shows the badge keeps this object (it has no
/// signals, so it needs no attachment) and parents `widget`, which starts
/// hidden and floating.
///
/// Threading: main actor.
public final class AgentBadge {
    public let widget: UnsafeMutablePointer<GtkWidget>
    public private(set) var state: AgentBadgeState?

    private let countLabel: UnsafeMutablePointer<GtkWidget>
    private var glyph: UnsafeMutablePointer<GtkWidget>?
    private var glyphPhase: AgentBadgeState.Phase?
    private let speaks: Bool

    /// - Parameter speaks: false where the badge's row already says the
    ///   state to a screen reader (the Agents section), so it is not said
    ///   twice.
    public init(speaks: Bool = true) {
        Self.sheet.installOnce()
        self.speaks = speaks
        countLabel = gtk_label_new(nil)!
        gtk_widget_add_css_class(countLabel, Self.countClass)
        gtk_widget_set_visible(countLabel, 0)
        widget = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 2)!
        gtk_widget_add_css_class(widget, Self.badgeClass)
        gtk_widget_set_valign(widget, GTK_ALIGN_CENTER)
        gtk_widget_set_halign(widget, GTK_ALIGN_CENTER)
        gtk_box_append(terminal_gtk_box(widget), countLabel)
        gtk_widget_set_visible(widget, 0)
        if !speaks { terminal_accessible_set_hidden(terminal_gtk_accessible(widget), 1) }
    }

    /// Shows `state`, or hides the badge for nil. Changes only what
    /// differs, so a streaming render costs nothing.
    public func apply(_ state: AgentBadgeState?) {
        guard state != self.state else { return }
        let previous = self.state
        self.state = state
        guard let state else {
            gtk_widget_set_visible(widget, 0)
            return
        }
        if previous?.phase != state.phase {
            for phase in AgentBadgeState.Phase.allCases {
                gtk_widget_remove_css_class(widget, phase.rawValue)
            }
            gtk_widget_add_css_class(widget, state.phase.rawValue)
            if state.wantsAttention {
                gtk_widget_add_css_class(widget, Self.capsuleClass)
            } else {
                gtk_widget_remove_css_class(widget, Self.capsuleClass)
            }
            replaceGlyph(for: state.phase)
        }
        if state.count > 1 {
            gtk_label_set_text(terminal_gtk_label(countLabel), "\(state.count)")
            gtk_widget_set_visible(countLabel, 1)
        } else {
            gtk_widget_set_visible(countLabel, 0)
        }
        let description = state.description
        gtk_widget_set_tooltip_text(widget, description)
        if speaks { Widgets.setAccessibleLabel(widget, description) }
        gtk_widget_set_visible(widget, 1)
    }

    private func replaceGlyph(for phase: AgentBadgeState.Phase) {
        guard glyphPhase != phase else { return }
        glyphPhase = phase
        if let glyph { gtk_box_remove(terminal_gtk_box(widget), glyph) }
        let made: UnsafeMutablePointer<GtkWidget>
        switch phase {
        case .created, .idle:
            made = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
            gtk_widget_add_css_class(made, Self.ringClass)
        case .working:
            made = gtk_spinner_new()!
            gtk_spinner_start(terminal_gtk_spinner(made))
        case .blocked:
            made = Self.symbol("dialog-warning-symbolic", size: 10)
        case .done:
            made = Self.symbol("object-select-symbolic", size: 10)
        case .unknown:
            made = Self.symbol("dialog-question-symbolic", size: 10)
        }
        gtk_widget_add_css_class(made, Self.glyphClass)
        gtk_widget_set_valign(made, GTK_ALIGN_CENTER)
        // The badge speaks for itself; its parts say nothing.
        terminal_accessible_set_hidden(terminal_gtk_accessible(made), 1)
        gtk_box_prepend(terminal_gtk_box(widget), made)
        glyph = made
    }

    private static func symbol(_ name: String, size: Int32) -> UnsafeMutablePointer<GtkWidget> {
        let image = gtk_image_new_from_icon_name(name)!
        gtk_image_set_pixel_size(terminal_gtk_image(image), size)
        return image
    }

    // MARK: - Style

    public static let badgeClass = "terminal-agent-badge"
    static let capsuleClass = "capsule"
    static let ringClass = "terminal-agent-ring"
    static let glyphClass = "terminal-agent-glyph"
    static let countClass = "terminal-agent-count"

    /// The badge's sheet: macOS's 15-point height, 13-point glyph box and
    /// 1.5-point rings, the capsule's tint at about a fifth of its colour.
    static let styleSheet = """
    .\(badgeClass) { min-height: 15px; border-radius: 8px; }
    .\(badgeClass).\(capsuleClass) { padding: 0 4px 0 3px; }
    .\(badgeClass).blocked { background-color: alpha(@warning_color, 0.22); color: @warning_color; }
    .\(badgeClass).done { background-color: alpha(@success_color, 0.22); color: @success_color; }
    .\(badgeClass).working { color: @accent_color; }
    .\(badgeClass).created, .\(badgeClass).idle, .\(badgeClass).unknown { color: alpha(currentColor, 0.6); }
    .\(badgeClass) .\(glyphClass) { min-width: 13px; min-height: 13px; }
    .\(badgeClass) spinner.\(glyphClass) { min-width: 11px; min-height: 11px; margin: 1px; }
    .\(badgeClass) .\(ringClass) {
        min-width: 7px; min-height: 7px; margin: 1.5px;
        border-radius: 999px; border: 1.5px solid alpha(currentColor, 0.55);
    }
    .\(badgeClass).created .\(ringClass) { border-style: dotted; border-color: currentColor; }
    .\(badgeClass).idle .\(ringClass) { border-width: 1.3px; }
    .\(badgeClass).unknown image { opacity: 0.6; }
    .\(countClass) { font-size: 9px; font-weight: 600; font-feature-settings: "tnum"; }
    """

    /// The sheet on the default display, as the layout's own sheet is.
    static let sheet = DisplayStyleSheet(styleSheet)
}
