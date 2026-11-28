//
//  TerminalProgressBar.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkInterop
import TerminalPane

/// The OSC 9;4 progress bar: a 2-point bar along the pane's top edge, the
/// Linux counterpart of the macOS `GhosttyTerminalProgressBarView`. It
/// draws `TerminalProgressModel` on a canvas that never takes an event, so a
/// selection or a click at the top row passes straight through it.
///
/// Colours are the desktop's, as macOS uses its system colours rather than
/// the terminal's: libadwaita's accent for a running or indeterminate task,
/// its error colour, and its warning colour for a paused one.
///
/// Timers: the 15 s expiry is a GLib timeout; the indeterminate sweep and a
/// determinate width change are frame-clock ticks that run only while the
/// bar shows on a mapped canvas. `close()` stops all of them, and each holds
/// the bar weakly.
public final class TerminalProgressBar {
    let canvas: PaneOverlayCanvas
    public private(set) var model = TerminalProgressModel()
    /// A determinate bar's filled width as drawn, mid-animation included;
    /// nil when no determinate bar has been drawn since the bar was shown.
    public private(set) var drawnWidth: Double?

    private var expiryTimer: GLibTimeout?
    /// A determinate bar gliding to its new width.
    private var widthAnimation: OverlayFade?
    /// When the indeterminate sweep started, for its phase.
    private var sweepStart = 0.0
    private var isClosed = false

    init() {
        canvas = PaneOverlayCanvas()
        gtk_widget_set_halign(canvas.widget, GTK_ALIGN_FILL)
        gtk_widget_set_valign(canvas.widget, GTK_ALIGN_START)
        gtk_widget_set_size_request(canvas.widget, -1, Int32(TerminalProgressModel.height))
        gtk_widget_set_visible(canvas.widget, 0)
        canvas.onDraw = { [weak self] cairo, width, height in self?.draw(cairo, width: width, height: height) }
        canvas.onMap = { [weak self] in self?.startAnimation() }
    }

    /// Stops the expiry timer and any animation and hides the bar.
    /// Idempotent.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        clear()
    }

    // MARK: - Reports

    func apply(state: TerminalPaneProgressState, percent: Int?) {
        guard !isClosed else { return }
        let wasVisible = model.isVisible
        let restartsExpiry = model.apply(state: state, percent: percent)
        expiryTimer?.cancel()
        expiryTimer = nil
        guard model.isVisible else {
            clear()
            return
        }
        if restartsExpiry {
            expiryTimer = GLibTimeout.once(after: UInt32(TerminalProgressModel.expiry * 1000)) { [weak self] in
                guard let self else { return }
                expiryTimer = nil
                clear()
            }
        }
        if !wasVisible {
            drawnWidth = nil
            sweepStart = PaneOverlayCanvas.now
        }
        gtk_widget_set_visible(canvas.widget, 1)
        startAnimation()
        canvas.redraw()
    }

    /// State 0, the expiry, or closing: hidden, with nothing left running.
    private func clear() {
        expiryTimer?.cancel()
        expiryTimer = nil
        model.clear()
        canvas.stopTicking()
        widthAnimation = nil
        drawnWidth = nil
        gtk_widget_set_visible(canvas.widget, 0)
    }

    // MARK: - Animation

    /// Starts the ticks the current display needs: the endless sweep, or a
    /// 0.2 s glide of a determinate bar to its new width. None while the
    /// canvas is unmapped; mapping it calls this again.
    private func startAnimation() {
        canvas.stopTicking()
        widthAnimation = nil
        switch model.display {
        case .hidden:
            return
        case .indeterminate:
            drawnWidth = nil
            canvas.startTicking { [weak self] _ in
                guard let self, case .indeterminate = model.display else { return false }
                canvas.redraw()
                return true
            }
        case .determinate(let percent, _):
            let width = Double(gtk_widget_get_width(canvas.widget))
            let target = TerminalProgressModel.determinateWidth(percent: percent, width: width)
            // The first report of a bar, or one while unmapped, shows at
            // once, as macOS's bar layer starts at its first frame.
            guard let from = drawnWidth, from != target, canvas.isMapped else { return }
            let animation = OverlayFade(
                from: from, to: target, start: PaneOverlayCanvas.now,
                duration: TerminalProgressModel.determinateDuration
            )
            widthAnimation = animation
            canvas.startTicking { [weak self] time in
                guard let self, widthAnimation == animation else { return false }
                canvas.redraw()
                guard animation.isFinished(at: time) else { return true }
                widthAnimation = nil
                return false
            }
        }
    }

    // MARK: - Drawing

    private func draw(_ cairo: OpaquePointer, width: Double, height: Double) {
        switch model.display {
        case .hidden:
            return
        case .determinate(let percent, let tone):
            // Measured against the width now, so a resize mid-glide lands
            // where the bar belongs.
            let target = TerminalProgressModel.determinateWidth(percent: percent, width: width)
            let filled = widthAnimation.map { min($0.value(at: PaneOverlayCanvas.now), width) } ?? target
            drawnWidth = filled
            OverlayPaint.setColor(cairo, color(for: tone), alpha: 1)
            OverlayPaint.fill(cairo, CGRect(x: 0, y: 0, width: filled, height: height))
        case .indeterminate(let tone):
            let color = color(for: tone)
            OverlayPaint.setColor(cairo, color, alpha: TerminalProgressModel.trackAlpha)
            OverlayPaint.fill(cairo, CGRect(x: 0, y: 0, width: width, height: height))
            let segment = TerminalProgressModel.indeterminateSegment(
                width: width, elapsed: PaneOverlayCanvas.now - sweepStart
            )
            OverlayPaint.setColor(cairo, color, alpha: 1)
            OverlayPaint.fill(cairo, CGRect(x: segment.x, y: 0, width: segment.width, height: height))
        }
    }

    /// libadwaita's named colour for `tone`, from the canvas's style so it
    /// follows the light or dark style and a theme that overrides it, with
    /// libadwaita 1.1's own value where no theme defines one.
    public func color(for tone: TerminalProgressModel.Tone) -> GdkRGBA {
        let (name, fallback): (String, UInt32) = switch tone {
        case .normal: ("accent_bg_color", 0x3584e4)
        case .error: ("error_bg_color", 0xe01b24)
        case .paused: ("warning_bg_color", 0xe5a50a)
        }
        var color = GdkRGBA()
        if gtk_style_context_lookup_color(gtk_widget_get_style_context(canvas.widget), name, &color) != 0 {
            return color
        }
        return GdkRGBA(
            red: Float((fallback >> 16) & 0xff) / 255, green: Float((fallback >> 8) & 0xff) / 255,
            blue: Float(fallback & 0xff) / 255, alpha: 1
        )
    }

    // MARK: - Checks

    /// The 15 s expiry is set.
    public var hasExpiryTimer: Bool { expiryTimer?.isActive ?? false }
    /// The sweep or a width glide is running on the frame clock.
    public var isAnimating: Bool { canvas.isTicking }

    /// What the bar shows; `.hidden` also while its canvas is not visible.
    public var display: TerminalProgressModel.Display {
        gtk_widget_get_visible(canvas.widget) != 0 ? model.display : .hidden
    }
}
