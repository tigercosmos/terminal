//
//  StyleSheetTests.swift
//  TerminalLinux
//

import CGtk
import GtkTestSupport
import Testing

@testable import GtkInterop

@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct StyleSheetTests {
    private func colors(foreground: String) -> ThemeColors {
        ThemeColors(
            terminalBackground: "#101010", terminalForeground: foreground, accent: "#3584e4",
            added: "#26a269", removed: "#c01c28", sidebarBackground: "#1a1a1a"
        )
    }

    /// The static sheet uses a color only the color provider defines, and
    /// follows it when the theme changes.
    @Test func staticSheetFollowsRegeneratedColors() throws {
        let sheets = try #require(StyleSheets())
        defer { sheets.remove() }
        #expect(sheets.loadStatic(".gtkinterop-test { color: @term_fg; }").isEmpty)
        #expect(sheets.apply(colors(foreground: "#ff0000")).isEmpty)

        let label = owned(gtk_label_new("x")!)
        defer { g_object_unref(label) }
        gtk_widget_add_css_class(label, "gtkinterop-test")
        #expect(color(of: label) == [1, 0, 0])

        sheets.apply(colors(foreground: "#00ff00"))
        #expect(color(of: label) == [0, 1, 0])
    }

    @Test func parseErrorsComeBack() throws {
        let sheets = try #require(StyleSheets())
        defer { sheets.remove() }
        #expect(!sheets.loadStatic("label { colr: red; }").isEmpty)
        #expect(sheets.apply(colors(foreground: "not a color")) == ["@term_fg: not a color"])
    }

    /// A piece's own sheet applies once installed, and a second install
    /// changes nothing. It stays on the display for the rest of the run, so
    /// its class is one no other test uses.
    @Test func aPieceSheetAppliesOnceInstalled() {
        let label = owned(gtk_label_new("x")!)
        defer { g_object_unref(label) }
        gtk_widget_add_css_class(label, "gtkinterop-piece-sheet-test")
        let before = color(of: label)

        let sheet = DisplayStyleSheet(".gtkinterop-piece-sheet-test { color: #0000ff; }")
        sheet.installOnce()
        #expect(before != [0, 0, 1])
        #expect(color(of: label) == [0, 0, 1])
        sheet.installOnce()
        #expect(color(of: label) == [0, 0, 1])
    }

    private func color(of widget: UnsafeMutablePointer<GtkWidget>) -> [Float] {
        var rgba = GdkRGBA()
        gtk_style_context_get_color(gtk_widget_get_style_context(widget), &rgba)
        return [rgba.red, rgba.green, rgba.blue]
    }
}

/// Theme values are parsed, never pasted into CSS; needs no display.
struct ThemeColorRuleTests {
    @Test func invalidValuesAreDroppedNotInjected() {
        let colors = ThemeColors(
            terminalBackground: "#000", terminalForeground: "rgb(255, 255, 255)",
            accent: "red; } * { color: blue", added: "#26a269", removed: "#c01c28", sidebarBackground: "#1a1a1a"
        )
        let rules = colors.defineColorRules()
        #expect(rules.invalid == ["accent"])
        #expect(!rules.css.contains("}"))
        #expect(rules.css.contains("@define-color term_bg rgb(0,0,0);"))
        #expect(rules.css.contains("@define-color term_fg rgb(255,255,255);"))
        #expect(rules.css.split(separator: "\n").count == 5)
    }
}
