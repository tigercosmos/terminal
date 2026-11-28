//
//  PointerTypes.swift
//  TerminalLinux
//

import Foundation
import TerminalSurface

// The vocabulary between `PointerController` and the GTK layer that drives it:
// neutral input events in, actions out. Nothing here names a toolkit type, so
// the controller runs under `swift test` with no display. Where a value comes
// straight from GDK, its initializer takes the raw GDK number and says which
// GDK constant it decodes, which keeps the GTK side to plain forwarding.

// MARK: - Inputs

/// The `TERMINAL_MODE_*` bits that change what the pointer does. Same raw
/// values as the bridge's header, so `terminal_alacritty_mode` passes straight
/// through `init(rawValue:)`.
public nonisolated struct PointerTerminalMode: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let alternateScreen = PointerTerminalMode(rawValue: 1 << 2)
    /// Any of the three tracking modes below is on. The bridge sets it
    /// alongside them, and it is the bit that decides whether a click is the
    /// program's or the user's.
    public static let mouseReporting = PointerTerminalMode(rawValue: 1 << 4)
    /// DECSET 1000: presses and releases.
    public static let mouseClick = PointerTerminalMode(rawValue: 1 << 6)
    /// DECSET 1002: also motion while a button is held.
    public static let mouseDrag = PointerTerminalMode(rawValue: 1 << 7)
    /// DECSET 1003: also motion with no button held.
    public static let mouseMotion = PointerTerminalMode(rawValue: 1 << 8)
    /// DECSET 1006: reports as `CSI < … M/m` rather than three raw bytes.
    public static let sgrMouse = PointerTerminalMode(rawValue: 1 << 9)
    /// DECSET 1007: the wheel sends cursor keys while the alternate screen is up.
    public static let alternateScroll = PointerTerminalMode(rawValue: 1 << 10)
}

/// Modifier keys held during a pointer event.
public nonisolated struct PointerModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let shift = PointerModifiers(rawValue: 1 << 0)
    public static let control = PointerModifiers(rawValue: 1 << 1)
    public static let alt = PointerModifiers(rawValue: 1 << 2)
    public static let superKey = PointerModifiers(rawValue: 1 << 3)

    /// Decodes a `GdkModifierType` — what `gdk_event_get_modifier_state` and
    /// `gtk_event_controller_get_current_event_state` return. The bit values
    /// are `GDK_SHIFT_MASK`, `GDK_CONTROL_MASK`, `GDK_ALT_MASK` and
    /// `GDK_SUPER_MASK`, stable GDK 4 ABI; the button and lock bits are dropped.
    public init(gdkState: UInt32) {
        var modifiers: PointerModifiers = []
        if gdkState & (1 << 0) != 0 { modifiers.insert(.shift) }
        if gdkState & (1 << 2) != 0 { modifiers.insert(.control) }
        if gdkState & (1 << 3) != 0 { modifiers.insert(.alt) }
        if gdkState & (1 << 26) != 0 { modifiers.insert(.superKey) }
        self = modifiers
    }
}

public nonisolated enum PointerButton: Hashable, Sendable {
    case primary
    case middle
    case secondary

    /// From `gtk_gesture_single_get_current_button`: 1, 2 and 3. Nil for the
    /// rest — the back and forward buttons have no meaning in a pane.
    public init?(gdkButton: UInt32) {
        switch gdkButton {
        case 1: self = .primary
        case 2: self = .middle
        case 3: self = .secondary
        default: return nil
        }
    }

    /// The xterm button number: the low two bits of a report's `Cb`.
    var reportCode: Int {
        switch self {
        case .primary: 0
        case .middle: 1
        case .secondary: 2
        }
    }
}

/// One vertical scroll step, signed the way GTK signs it: positive moves the
/// view down, toward newer output.
///
/// GTK 4.6 has no scroll unit (`gdk_scroll_event_get_unit` arrived in 4.8),
/// so the two cases are told apart by what produced the event rather than by
/// the size of its delta.
public nonisolated enum PointerScroll: Equatable, Sendable {
    /// A mouse wheel: one per detent, fractional on a high-resolution wheel.
    case wheel(notches: CGFloat)
    /// A touchpad or trackpoint, or a step of a kinetic glide: continuous,
    /// in GTK's scroll units.
    case smooth(units: CGFloat)
}

/// Everything the GTK layer forwards. Points are in the widget's own
/// coordinates — the space `PaneGeometry` measures in.
public nonisolated enum PointerEvent: Equatable, Sendable {
    /// `clickCount` is GtkGestureClick's `n_press`: 1, 2, 3 and on.
    case pressed(PointerButton, at: CGPoint, clickCount: Int, modifiers: PointerModifiers)
    case released(PointerButton, at: CGPoint, modifiers: PointerModifiers)
    case entered(at: CGPoint, modifiers: PointerModifiers)
    /// Any motion, button held or not; the controller knows which from its
    /// own press and release bookkeeping.
    case moved(to: CGPoint, modifiers: PointerModifiers)
    case left
    /// A modifier went down or up with the pointer still. This is what lets a
    /// link light up the moment the open modifier is pressed.
    case modifiersChanged(PointerModifiers)
    /// Fingers touched the touchpad: a glide in flight stops, as it does
    /// under any GTK scrolled window.
    case scrollBegan
    case scrolled(PointerScroll, modifiers: PointerModifiers)
    /// GTK's `decelerate`: the fingers lifted mid-swipe at `velocity` scroll
    /// units per second, GTK-signed. `time` in seconds on the frame clock.
    case decelerate(velocity: CGFloat, time: TimeInterval)
    /// A frame-clock tick while a glide is running, in seconds.
    case tick(time: TimeInterval)
}

/// What the controller needs to know about the emulator for one event. Cheap
/// to fill: `terminal_alacritty_mode`, `terminal_alacritty_display_offset`
/// and the snapshot's line counts, read fresh each time because output can
/// move any of them between two events.
public nonisolated struct PointerContext: Equatable, Sendable {
    public var mode: PointerTerminalMode
    public var geometry: PaneGeometry
    /// Lines the viewport sits above the live bottom.
    public var displayOffset: Int
    /// How far back the viewport can go: `total_lines - screen_lines`. Zero on
    /// the alternate screen, which keeps no history.
    public var scrollbackLines: Int

    public init(
        mode: PointerTerminalMode, geometry: PaneGeometry,
        displayOffset: Int = 0, scrollbackLines: Int = 0
    ) {
        self.mode = mode
        self.geometry = geometry
        self.displayOffset = displayOffset
        self.scrollbackLines = scrollbackLines
    }
}

/// A viewport cell, and the side of it the pointer is on — the bridge's
/// selection calls take all three.
public nonisolated struct PointerCell: Hashable, Sendable {
    public var line: Int
    public var column: Int
    public var rightHalf: Bool

    public init(line: Int, column: Int, rightHalf: Bool) {
        self.line = line
        self.column = column
        self.rightHalf = rightHalf
    }
}

/// A link under the pointer: `terminal_alacritty_url_at`'s answer, with its
/// inclusive viewport bounds — which can lie outside the viewport when a
/// soft-wrapped URL runs into the scrollback.
public nonisolated struct PointerLink: Hashable, Sendable {
    public var value: String
    public var startLine: Int
    public var startColumn: Int
    public var endLine: Int
    public var endColumn: Int

    public init(value: String, startLine: Int, startColumn: Int, endLine: Int, endColumn: Int) {
        self.value = value
        self.startLine = startLine
        self.startColumn = startColumn
        self.endLine = endLine
        self.endColumn = endColumn
    }
}

// MARK: - Outputs

/// The bridge's selection kinds; the raw value is what
/// `terminal_alacritty_selection_start` takes.
public nonisolated enum SelectionKind: UInt32, Sendable {
    case simple = 0
    /// Alacritty's semantic selection: a word.
    case word = 1
    case line = 2

    /// Double-click picks words and triple-click lines. A fourth click goes
    /// back to a plain selection rather than staying on lines, as on macOS.
    public init(clickCount: Int) {
        switch clickCount {
        case 2: self = .word
        case 3: self = .line
        default: self = .simple
        }
    }
}

public nonisolated enum PointerShape: Sendable {
    /// The pane's own pointer: the text beam, or whatever shape the program
    /// last asked for with OSC 22.
    case terminal
    /// Over a link that the open modifier would follow.
    case link
}

/// What the GTK layer carries out, in array order. Each case names the
/// bridge or toolkit call it stands for in its comment.
public nonisolated enum PointerAction: Equatable, Sendable {
    /// `gtk_widget_grab_focus`. Every press focuses the pane first.
    case grabFocus
    /// `terminal_alacritty_write_control`: a mouse report, which must not
    /// yank the user's scrollback to the bottom the way typed input does.
    case writeControl([UInt8])
    /// `terminal_alacritty_selection_start`, then redraw.
    case startSelection(PointerCell, kind: SelectionKind)
    /// `terminal_alacritty_selection_extend`; when it returns false — no
    /// selection to grow — `terminal_alacritty_selection_start` with `orStart`.
    /// Then redraw.
    case extendSelection(PointerCell, orStart: SelectionKind)
    /// `terminal_alacritty_selection_update`, then redraw.
    case updateSelection(PointerCell)
    /// A selection gesture ended and may hold text: read
    /// `terminal_alacritty_selection_text` and, when it is not empty, put it
    /// on the PRIMARY selection.
    case publishPrimarySelection
    /// Read PRIMARY and paste it, through the same encoding a Ctrl+Shift+V
    /// paste uses.
    case pastePrimarySelection
    /// `terminal_alacritty_scroll`, positive toward older output. Already
    /// clamped to the scrollback, so it is never a no-op. Redraw every row and
    /// update the scrollbar.
    case scrollViewport(lines: Int)
    /// Draw the grid this many points above its row-aligned position:
    /// `SurfaceFrame.translation.y` is the negation. Within `0...cellHeight`
    /// and on a device pixel. Rows are unchanged, so a redraw can reuse every
    /// cached instance; it needs the overscan row whenever this is not zero.
    case setSubrowOffset(CGFloat)
    /// Alternate scroll: `count` cursor-up or cursor-down keys, encoded by the
    /// key module for the current cursor-key mode, through
    /// `terminal_alacritty_write_control`.
    case sendCursorKeys(up: Bool, count: Int)
    /// Underline this link, or none; redraw.
    case setHoveredLink(PointerLink?)
    /// Hand the link to the app to open.
    case openLink(PointerLink)
    /// The pane's context menu at `at`, with link items when `link` is set.
    case showContextMenu(at: CGPoint, link: PointerLink?)
    /// `gtk_widget_set_cursor`. Emitted only on change.
    case setPointerShape(PointerShape)
    /// `gtk_widget_add_tick_callback`, forwarding each frame as `.tick`.
    case startTicks
    /// Remove that tick callback.
    case stopTicks
}

/// Tuning, and the one Linux convention a user might expect to change.
public nonisolated struct PointerConfiguration: Equatable, Sendable {
    /// Held to underline a link and to open it on click. Control on Linux,
    /// where GNOME Terminal, Konsole and VTE all use it; Command on macOS.
    public var linkModifier: PointerModifiers = .control
    /// Lines per wheel detent. Three, as Alacritty's own Linux build scrolls;
    /// macOS needs no multiplier because its wheel deltas arrive accelerated.
    public var linesPerWheelNotch: CGFloat = 3
    /// Points per GTK smooth-scroll unit. GTK 4.6 divides a Wayland axis value
    /// by ten, and xf86-input-libinput reports a touchpad's travel at about
    /// fifteen pixels a unit, so ten points tracks the fingers closely.
    public var pointsPerSmoothUnit: CGFloat = 10
    /// The exponential decay rate of a glide, per second. Four is the
    /// deceleration friction GtkScrolledWindow uses.
    public var kineticFriction: CGFloat = 4
    /// A glide stops once it is slower than this, in points per second.
    public var kineticStopSpeed: CGFloat = 10

    public init() {}
}
