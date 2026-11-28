//
//  ThemePreview.swift
//  TerminalLinux
//
//  `ThemePreview` and `MiniWindow` in terminal/SettingsView.swift at
//  c8401e4.
//

import CGtk
import Foundation
import GtkInterop
import WorkspaceModel

/// The two chosen themes as miniature windows, dark then light: sidebar,
/// window buttons, a tab and a few lines of output in each theme's real
/// colours — macOS's `MiniWindow`, enough of Terminal's layout to read at
/// thumbnail size. macOS draws them on its Appearance picker; that is a
/// plain list here, so they sit under the two theme pickers they show.
///
/// Ownership: the settings window holds it; GTK owns `widget` once it is in
/// the window.
final class ThemePreviewStrip {
    let widget: UnsafeMutablePointer<GtkWidget>
    /// What each miniature shows, for `render` and for tests.
    private(set) var names: (dark: String, light: String) = (ThemeNames.defaultDark, ThemeNames.defaultLight)
    private let dark = MiniWindowCanvas(dark: true)
    private let light = MiniWindowCanvas(dark: false)

    /// macOS's 76 × 50 points, at twice the size: the miniature is alone on
    /// its row here, not one of three options.
    static let size = (width: 152.0, height: 100.0)

    init() {
        func column(_ canvas: MiniWindowCanvas, _ title: String) -> UnsafeMutablePointer<GtkWidget> {
            let label = Widgets.label(title, classes: [CSSClass.caption, CSSClass.dimLabel], xalign: 0.5)
            return Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 6, [canvas.widget, label])
        }
        widget = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 18, [
            column(dark, SettingsText.title(of: .dark)), column(light, SettingsText.title(of: .light)),
        ])
        gtk_widget_set_halign(widget, GTK_ALIGN_CENTER)
        gtk_widget_set_margin_top(widget, 12)
        gtk_widget_set_margin_bottom(widget, 12)
        Widgets.setAccessibleLabel(dark.widget, SettingsText.darkTheme)
        Widgets.setAccessibleLabel(light.widget, SettingsText.lightTheme)
    }

    /// Shows these two themes; redraws only what changed.
    func show(dark darkName: String, light lightName: String) {
        if names.dark != darkName { dark.show(darkName) }
        if names.light != lightName { light.show(lightName) }
        names = (darkName, lightName)
    }
}

/// One miniature window on a `GtkDrawingArea`.
private final class MiniWindowCanvas {
    let widget: UnsafeMutablePointer<GtkWidget>
    private let box: MiniWindowBox

    init(dark: Bool) {
        widget = gtk_drawing_area_new()!
        box = MiniWindowBox(dark: dark)
        gtk_widget_set_size_request(widget, Int32(ThemePreviewStrip.size.width), Int32(ThemePreviewStrip.size.height))
        gtk_widget_set_halign(widget, GTK_ALIGN_CENTER)
        // `GtkDrawingArea` is a plain struct over `GtkWidget` in GTK 4.6; the
        // cast is the C macro's, without its runtime check.
        let area = UnsafeMutableRawPointer(widget).assumingMemoryBound(to: GtkDrawingArea.self)
        gtk_drawing_area_set_draw_func(area, miniWindowDrawThunk, Unmanaged.passRetained(box).toOpaque(), releaseMiniWindowBox)
    }

    func show(_ name: String) {
        box.name = name
        gtk_widget_queue_draw(widget)
    }
}

/// What GTK holds for the draw function until the widget is finalized.
private final class MiniWindowBox {
    let dark: Bool
    var name: String

    init(dark: Bool) {
        self.dark = dark
        name = dark ? ThemeNames.defaultDark : ThemeNames.defaultLight
    }

    /// `MiniWindow.body`, in its 76 × 50 point coordinates scaled to the
    /// canvas.
    func draw(_ cairo: OpaquePointer, width: Double, height: Double) {
        let palette = ThemeCatalog.palette(named: name, dark: dark)
        let chrome = ThemeCatalog.themeColors(named: name, dark: dark)
        let text = palette.foreground
        let cursor = palette.cursor

        cairo_save(cairo)
        cairo_scale(cairo, width / 76, height / 50)
        rounded(cairo, x: 0, y: 0, width: 76, height: 50, radius: 7)
        cairo_clip(cairo)

        fill(cairo, chrome.sidebar, 1, x: 0, y: 0, width: 22, height: 50)
        fill(cairo, palette.background, 1, x: 22, y: 0, width: 54, height: 50)

        // The sidebar: window buttons, then three project rows.
        for (index, color) in [UInt32(0xFF5F57), 0xFEBC2E, 0x28C840].enumerated() {
            set(cairo, color, 1)
            cairo_arc(cairo, 5 + 1.75 + Double(index) * 4.5, 5 + 1.75, 1.75, 0, 2 * Double.pi)
            cairo_fill(cairo)
        }
        for (row, barWidth) in [11.0, 8, 11].enumerated() {
            bar(cairo, text, 0.35, x: 5, y: 14.5 + Double(row) * 5.5, width: barWidth)
        }

        // The terminal: a tab, then prompt, output, output, prompt.
        set(cairo, text, 0.12)
        rounded(cairo, x: 27, y: 5, width: 14, height: 5, radius: 1.5)
        cairo_fill(cairo)
        let lines: [(cursor: Bool, width: Double, alpha: Double)] = [
            (true, 22, 0.8), (false, 30, 0.45), (false, 16, 0.45), (true, 7, 0.8),
        ]
        for (row, line) in lines.enumerated() {
            let y = 14.5 + Double(row) * 6
            var x = 27.0
            if line.cursor {
                bar(cairo, cursor, 1, x: x, y: y, width: 3)
                x += 5
            }
            bar(cairo, text, line.alpha, x: x, y: y, width: line.width)
        }
        cairo_restore(cairo)

        // The hairline, at the canvas's own scale so it stays half a point.
        rounded(cairo, x: 0.5, y: 0.5, width: width - 1, height: height - 1, radius: 7 * width / 76)
        set(cairo, dark ? 0xffffff : 0x000000, 0.15)
        cairo_set_line_width(cairo, 1)
        cairo_stroke(cairo)
    }

    private func bar(_ cairo: OpaquePointer, _ color: UInt32, _ alpha: Double, x: Double, y: Double, width: Double) {
        set(cairo, color, alpha)
        rounded(cairo, x: x, y: y, width: width, height: 2.5, radius: 1)
        cairo_fill(cairo)
    }

    private func fill(
        _ cairo: OpaquePointer, _ color: UInt32, _ alpha: Double, x: Double, y: Double, width: Double, height: Double
    ) {
        set(cairo, color, alpha)
        cairo_rectangle(cairo, x, y, width, height)
        cairo_fill(cairo)
    }

    private func set(_ cairo: OpaquePointer, _ color: UInt32, _ alpha: Double) {
        cairo_set_source_rgba(
            cairo, Double((color >> 16) & 0xff) / 255, Double((color >> 8) & 0xff) / 255, Double(color & 0xff) / 255,
            alpha
        )
    }

    private func rounded(
        _ cairo: OpaquePointer, x: Double, y: Double, width: Double, height: Double, radius: Double
    ) {
        let radius = min(radius, width / 2, height / 2)
        cairo_new_sub_path(cairo)
        cairo_arc(cairo, x + width - radius, y + radius, radius, -Double.pi / 2, 0)
        cairo_arc(cairo, x + width - radius, y + height - radius, radius, 0, Double.pi / 2)
        cairo_arc(cairo, x + radius, y + height - radius, radius, Double.pi / 2, Double.pi)
        cairo_arc(cairo, x + radius, y + radius, radius, Double.pi, 3 * Double.pi / 2)
        cairo_close_path(cairo)
    }
}

private nonisolated func miniWindowDrawThunk(
    _ area: UnsafeMutablePointer<GtkDrawingArea>?, _ cairo: OpaquePointer?,
    _ width: Int32, _ height: Int32, _ data: gpointer?
) {
    MainActor.assumeIsolated {
        guard let cairo, let data else { return }
        Unmanaged<MiniWindowBox>.fromOpaque(data).takeUnretainedValue()
            .draw(cairo, width: Double(width), height: Double(height))
    }
}

private nonisolated func releaseMiniWindowBox(_ data: gpointer?) {
    guard let data else { return }
    Unmanaged<MiniWindowBox>.fromOpaque(data).release()
}
