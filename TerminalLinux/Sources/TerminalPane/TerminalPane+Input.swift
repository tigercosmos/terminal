//
//  TerminalPane+Input.swift
//  TerminalLinux
//

import AlacrittyHost
import CGtk
import Foundation
import SurfaceKeys
import TerminalSurface

extension TerminalPane {
    // MARK: - Keys

    /// One `key-pressed`, start to finish. Returns whether the key was the
    /// pane's; false lets GTK propagate it to the window.
    ///
    /// The sequence: translate; let the shortcut table take it; otherwise ask
    /// the encoder who owns it. A key it must send (an Alt combination, a
    /// keypad key it claims) is written at once. Every other key is offered to
    /// the input method first, so it can compose with any key — and if it
    /// declines, the encoder's bytes are written, or the key is not the
    /// terminal's at all. A key declined while a composition is still open
    /// is dropped: it was the input method's.
    ///
    /// - Parameter event: The controller's current event, which the input
    ///   method needs to filter the key. Nil for a press that did not come
    ///   from GTK — a check driving this path directly — and then the input
    ///   method is treated as having declined, composition or not.
    @discardableResult
    public func handleKeyPress(
        keyval: UInt32, keycode: UInt32, state: UInt32, event: OpaquePointer? = nil
    ) -> Bool {
        let unicode = gdk_keyval_to_unicode(keyval)
        let control = state & GDKKeyTranslation.ModifierBit.control != 0
        let alt = state & GDKKeyTranslation.ModifierBit.alt != 0
        let asciiFallback = control || alt
            ? asciiCharacter(keycode: keycode, shifted: state & GDKKeyTranslation.ModifierBit.shift != 0)
            : 0
        let press = GDKKeyTranslation.translate(
            keyval: keyval, state: state, unicode: unicode, asciiFallback: asciiFallback
        )
        // The pane's own keys (Alt+C, Alt+V) by the key's Latin letter, as
        // GTK matches the app's accelerators on any layout.
        let shortcutPress = GDKKeyTranslation.shortcutPress(
            keyval: keyval, state: state, unicode: unicode, asciiFallback: asciiFallback
        )
        if let shortcut = shortcuts.first(where: { $0.trigger.matches(shortcutPress) }) {
            shortcut.action(self)
            return true
        }
        guard let session, !session.isClosed, !session.hasExited else { return false }

        // A Super or Hyper combination belongs to the desktop, and the encoder
        // says so by offering it onward with no bytes of its own. But GTK's
        // simple input method commits the bare letter for any modifier it does
        // not know — only Control and Alt stop it — so offering Super+A typed
        // "a" into the shell. Hand these back to GTK unseen. A composition in
        // progress is the exception: the input method owns every key until it
        // ends. Its release is kept from the input method too
        // (`handleKeyRelease`).
        if Self.belongsToDesktop(press.modifiers, isComposing: isComposing) {
            return false
        }

        let disposition = TerminalKeyEncoder.disposition(
            for: press.key, modifiers: press.modifiers,
            mode: TerminalInputMode(rawValue: session.mode), isComposing: isComposing
        )
        switch disposition {
        case .send(let bytes):
            writeTyped(bytes)
            return true
        case .offerToInputMethod(let fallback):
            if let event, gtk_im_context_filter_keypress(inputMethod, event) != 0 {
                return true
            }
            // A composition owns every key, as marked text does on macOS:
            // Enter or an arrow the input method declines must not reach the
            // shell from under the candidate it was choosing. Read after the
            // filter, so a key that ended the composition and was then let
            // through — a Hangul input method commits the syllable and passes
            // the arrow on — is an ordinary key again.
            if isComposing { return true }
            guard let fallback else { return false }
            writeTyped(fallback)
            return true
        }
    }

    /// A key released: offered to the input method, since some compose on
    /// releases — unless it is part of a Super or Hyper combination, whose
    /// press went back to GTK unseen. An input method that acts on the
    /// release would otherwise still commit the bare letter of Super+A.
    ///
    /// - Returns: Whether the release was the input method's to see; it is
    ///   offered only when `event`, the controller's current event, is
    ///   given.
    @discardableResult
    public func handleKeyRelease(state: UInt32, event: OpaquePointer? = nil) -> Bool {
        let modifiers = GDKKeyTranslation.modifiers(state: state)
        guard !Self.belongsToDesktop(modifiers, isComposing: isComposing) else { return false }
        if let event { _ = gtk_im_context_filter_keypress(inputMethod, event) }
        return true
    }

    /// A key with a desktop modifier is the desktop's, press and release
    /// alike, except while a composition is open: the input method owns
    /// every key until it ends.
    static func belongsToDesktop(_ modifiers: TerminalKeyModifiers, isComposing: Bool) -> Bool {
        modifiers.contains(.desktop) && !isComposing
    }

    /// Text the input method committed — `GtkIMContext::commit` — or text
    /// typed by other means that should behave exactly as if it had been.
    public func commitText(_ text: String) {
        guard !text.isEmpty else { return }
        writeTyped(Array(text.utf8))
    }

    /// Keystrokes: written as typed input, which moves the viewport to the
    /// live bottom, and the cursor shows at once.
    func writeTyped(_ bytes: [UInt8]) {
        guard let session, !bytes.isEmpty else { return }
        session.write(bytes)
        // Said even when the view was already at the bottom: a glide left
        // ticking would pull the prompt back into history, or reach a
        // full-screen program as cursor keys or wheel reports.
        onViewportJumped?()
        resetCursorBlink()
    }

    /// Whether an input method is composing: its preedit string is not
    /// empty. While it is, every key goes to it first, arrows and Enter too.
    public var isComposing: Bool { !preeditText.isEmpty }

    /// The ASCII character this hardware key types in the first layout that
    /// has one, for Ctrl combinations and the pane's Alt shortcuts on
    /// non-Latin layouts.
    private func asciiCharacter(keycode: UInt32, shifted: Bool) -> UInt32 {
        guard let display = gtk_widget_get_display(drawingArea) else { return 0 }
        var keys: UnsafeMutablePointer<GdkKeymapKey>?
        var keyvals: UnsafeMutablePointer<guint>?
        var count: Int32 = 0
        guard gdk_display_map_keycode(display, keycode, &keys, &keyvals, &count) != 0,
              let keys, let keyvals
        else { return 0 }
        defer {
            g_free(keys)
            g_free(keyvals)
        }
        let mappings = (0..<Int(count)).map { index in
            KeyboardLayoutFallback.Mapping(
                group: Int(keys[index].group), level: Int(keys[index].level),
                unicode: gdk_keyval_to_unicode(keyvals[index])
            )
        }
        return KeyboardLayoutFallback.asciiCharacter(in: mappings, shifted: shifted)
    }

    // MARK: - Scroll shortcuts

    /// Scrolls a page of rows, older output when `up`.
    public func scrollPage(up: Bool) {
        guard let session, let geometry else { return }
        session.scroll(lines: Int32(clamping: max(geometry.rows, 1) * (up ? 1 : -1)))
        viewportDidJump()
    }

    public func scrollToTop() {
        guard let session else { return }
        session.scroll(toOffset: session.scrollbackLineCount)
        viewportDidJump()
    }

    public func scrollToBottom() {
        session?.scroll(toOffset: 0)
        viewportDidJump()
    }

    /// Puts the viewport `fraction` of the way through the scrollback, 0 at
    /// the oldest row and 1 at the live bottom: the overlay scrollbar's drag,
    /// the macOS `scroll(toFraction:)`. Row arithmetic stays here, with the
    /// pane that knows its buffer.
    ///
    /// Measured against the history as it is now, from a fresh snapshot at
    /// every pointer motion, as the macOS view measures it: while output
    /// appends to the scrollback, the history the last frame saw is already
    /// short, and the thumb would land the viewport rows away from where it
    /// points. A snapshot is the viewport's cells, never the scrollback's.
    public func scroll(toFraction fraction: Double) {
        guard let session else { return }
        let history = session.scrollbackLineCount
        // The scrollbar runs oldest to newest; the display offset the other way.
        let fromTop = Int((Double(history) * min(max(fraction, 0), 1)).rounded())
        session.scroll(toOffset: history - min(fromTop, history))
        // A drag picks a row, not a position between two.
        viewportDidJump()
    }

    /// A keyboard jump lands on a row boundary, so a sub-row shift left over
    /// from a touchpad gesture is discarded with it.
    private func viewportDidJump() {
        onViewportJumped?()
        requestRedraw(fullDamage: true)
    }

    // MARK: - Clipboard surface

    /// The selected text, for a copy or the PRIMARY selection. Nil when
    /// nothing is selected.
    public func selectionText() -> String? {
        session?.selectionText()
    }

    /// Pastes `text` as the program asked to receive pastes — bracketed when
    /// it enabled bracketed paste, line feeds as carriage returns — moving the
    /// viewport to the live bottom. Confirmation is the caller's: see
    /// `TerminalPaste.pasteNeedsConfirmation`.
    public func paste(_ text: String) {
        guard let session, !text.isEmpty else { return }
        writeTyped(TerminalPaste.paste(text, mode: TerminalInputMode(rawValue: session.mode)))
    }

    // MARK: - Focus

    /// Keyboard focus as the user sees it: the drawing area holds GTK's focus
    /// and its window is the active one. `focusOverride` replaces it.
    public var hasEffectiveFocus: Bool {
        if let focusOverride { return focusOverride }
        return hasWindowFocus
    }

    private var hasWindowFocus: Bool {
        guard gtk_widget_has_focus(drawingArea) != 0,
              let root = gtk_widget_get_root(drawingArea),
              let window = terminal_gtk_window(UnsafeMutableRawPointer(root))
        else { return false }
        return gtk_window_is_active(window) != 0
    }

    /// Focus moved, or the window's activity did: the cursor goes hollow or
    /// solid, the blink starts or stops, the program hears about it if it
    /// asked, and the input method follows real focus.
    func focusDidChange() {
        guard !isClosed else { return }
        let windowFocus = hasWindowFocus
        if windowFocus != inputMethodHasFocus {
            inputMethodHasFocus = windowFocus
            if windowFocus {
                gtk_im_context_focus_in(inputMethod)
            } else {
                gtk_im_context_focus_out(inputMethod)
            }
        }
        updateCursorTimer()
        updateFocusReport()
        updateDirectoryPolling()
        requestRedraw(fullDamage: false)
    }

    /// DEC 1004: a program that asked is told when focus comes and goes —
    /// once per change, and as a protocol reply that leaves a scrolled-back
    /// viewport where it is.
    func updateFocusReport() {
        guard let session, !session.isClosed, !session.hasExited else { return }
        guard TerminalInputMode(rawValue: session.mode).contains(.focusReporting) else {
            lastReportedFocus = nil
            return
        }
        let focused = hasEffectiveFocus
        guard focused != lastReportedFocus else { return }
        lastReportedFocus = focused
        session.writeControl(Array((focused ? "\u{1b}[I" : "\u{1b}[O").utf8))
    }

    // MARK: - Composition

    /// `preedit-changed` and `preedit-end`: the input method's composition.
    func preeditDidChange() {
        var text: UnsafeMutablePointer<CChar>?
        var attributes: OpaquePointer?
        var cursor: Int32 = 0
        gtk_im_context_get_preedit_string(inputMethod, &text, &attributes, &cursor)
        // The input method's own attributes (which segment is converting)
        // are not shown, as on macOS: the whole composition is underlined.
        preeditText = text.map { String(cString: $0) } ?? ""
        g_free(text)
        if let attributes { pango_attr_list_unref(attributes) }
        updatePreeditOverlay()
    }

    /// Places the composition at `terminal_alacritty_composition_anchor` and
    /// tells the input method where it is, so its candidate window opens
    /// beside it. Called when the composition changes and after every frame:
    /// output and resizes move the anchor.
    func updatePreeditOverlay() {
        guard !isClosed, let geometry, let anchor = session?.compositionAnchor() else {
            gtk_widget_set_visible(preeditLabel, 0)
            return
        }
        let metrics = geometry.metrics
        let cell = geometry.origin(line: anchor.line, column: anchor.column)
        var location = GdkRectangle(
            x: Int32(cell.x), y: Int32(cell.y),
            width: Int32(metrics.cellWidth), height: Int32(metrics.cellHeight)
        )

        if preeditText.isEmpty {
            gtk_widget_set_visible(preeditLabel, 0)
        } else {
            let label = terminal_gtk_label(preeditLabel)
            if String(cString: gtk_label_get_text(label)) != preeditText {
                gtk_label_set_text(label, preeditText)
            }
            // Shown before it is measured: GTK measures a hidden widget as
            // nothing at all.
            gtk_widget_set_visible(preeditLabel, 1)
            var natural: Int32 = 0
            gtk_widget_measure(preeditLabel, GTK_ORIENTATION_HORIZONTAL, -1, nil, &natural, nil, nil)
            // GTK counts a widget's margins in its measure, and the margins
            // are how the last call placed it. Left in, every other call saw
            // a composition as wide as the pane and threw it — and the
            // candidate window — to the left edge and back.
            natural -= gtk_widget_get_margin_start(preeditLabel) + gtk_widget_get_margin_end(preeditLabel)
            let padding = geometry.padding.x
            let viewWidth = geometry.viewSize.width
            let usableWidth = max(viewWidth - padding * 2, metrics.cellWidth)
            let width = min(max(CGFloat(natural), metrics.cellWidth), usableWidth)
            // Near the right edge the composition grows back over the line
            // rather than past the pane, as a native text field keeps its
            // text in view.
            let left = max(padding, min(cell.x, viewWidth - padding - width))
            gtk_widget_set_margin_start(preeditLabel, Int32(left))
            gtk_widget_set_margin_end(preeditLabel, Int32(max(viewWidth - left - width, 0)))
            gtk_widget_set_margin_top(preeditLabel, Int32(cell.y))
            gtk_widget_set_size_request(preeditLabel, -1, Int32(metrics.cellHeight))
            // Beside the text, wherever the right edge pushed it.
            location.x = Int32(left)
        }

        if lastCursorLocation.map({ !Self.same($0, location) }) ?? true {
            lastCursorLocation = location
            gtk_im_context_set_cursor_location(inputMethod, &location)
        }
    }

    private static func same(_ lhs: GdkRectangle, _ rhs: GdkRectangle) -> Bool {
        lhs.x == rhs.x && lhs.y == rhs.y && lhs.width == rhs.width && lhs.height == rhs.height
    }

    #if DEBUG
    /// Sets the composition the way an input method does and says where the
    /// overlay landed, in the drawing area's points — the macOS view's
    /// `automationCompose`, for checks that have no input method to drive.
    /// Nil when the overlay is hidden.
    public func automationCompose(_ text: String) -> CGRect? {
        preeditText = text
        updatePreeditOverlay()
        return automationCompositionFrame
    }

    /// Where the composition overlay is, in the drawing area's points; nil
    /// when it is hidden. For a composition a check's input method made.
    public var automationCompositionFrame: CGRect? {
        guard gtk_widget_get_visible(preeditLabel) != 0, let geometry else { return nil }
        let left = CGFloat(gtk_widget_get_margin_start(preeditLabel))
        let right = CGFloat(gtk_widget_get_margin_end(preeditLabel))
        return CGRect(
            x: left, y: CGFloat(gtk_widget_get_margin_top(preeditLabel)),
            width: geometry.viewSize.width - left - right, height: geometry.metrics.cellHeight
        )
    }

    /// The pane's input method, a GtkIMMulticontext, for a check that puts
    /// an input method of its own behind it.
    public var automationInputMethod: UnsafeMutablePointer<GtkIMContext> { inputMethod }

    /// Where the input method was last told the composition is.
    public var automationCursorLocation: CGRect? {
        lastCursorLocation.map {
            CGRect(x: Int($0.x), y: Int($0.y), width: Int($0.width), height: Int($0.height))
        }
    }
    #endif

    /// The composition's font and colours: the terminal's regular face in its
    /// foreground over its background, underlined, as the macOS field draws
    /// marked text.
    func updatePreeditStyle() {
        let hex = { (packed: UInt32) in String(format: "#%06x", packed & 0xffffff) }
        let css = """
            label.terminal-preedit {
              font-family: "\(font.family)";
              font-size: \(Int(font.size))px;
              color: \(hex(palette.foreground));
              background-color: \(hex(palette.background));
              text-decoration-line: underline;
              padding: 0;
            }
            """
        gtk_css_provider_load_from_data(preeditStyle, css, -1)
    }
}
