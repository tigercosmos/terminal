//
//  StyleSheets.swift
//  TerminalLinux
//

import CGtk

/// CSS class names the app's widgets and stylesheet share, so a renamed
/// class is a compile error rather than a silently unstyled widget. Starts
/// with libadwaita's own classes the panels use; add the app's next to them
/// as the stylesheet grows.
public enum CSSClass {
    // libadwaita and GTK
    public static let dimLabel = "dim-label"
    public static let heading = "heading"
    public static let caption = "caption"
    public static let monospace = "monospace"
    public static let numeric = "numeric"
    public static let flat = "flat"
    public static let circular = "circular"
    public static let suggestedAction = "suggested-action"
    public static let destructiveAction = "destructive-action"
    public static let navigationSidebar = "navigation-sidebar"
    public static let card = "card"
    public static let toolbar = "toolbar"
    public static let osd = "osd"
    public static let error = "error"
    public static let warning = "warning"
    public static let accent = "accent"

    // The app's own
    public static let sidebar = "terminal-sidebar"
}

/// The terminal theme's colors the rest of the UI follows, as the named
/// colors the static stylesheet refers to: `@term_bg`, `@term_fg`,
/// `@accent`, `@added`, `@removed`, `@sidebar_bg`.
public struct ThemeColors: Equatable {
    /// Any CSS color GDK parses: `#1e1e2e`, `rgb(30, 30, 46)`, `rgba(…)`.
    public var terminalBackground: String
    public var terminalForeground: String
    public var accent: String
    public var added: String
    public var removed: String
    public var sidebarBackground: String

    public init(
        terminalBackground: String, terminalForeground: String, accent: String, added: String,
        removed: String, sidebarBackground: String
    ) {
        self.terminalBackground = terminalBackground
        self.terminalForeground = terminalForeground
        self.accent = accent
        self.added = added
        self.removed = removed
        self.sidebarBackground = sidebarBackground
    }

    /// The `@define-color` rules, and the names whose value did not parse.
    ///
    /// Every value is parsed with `gdk_rgba_parse` and written back out by
    /// GDK, never pasted in: theme files are user-supplied, and a value like
    /// `red; } * { …` would otherwise inject rules into the app's CSS. A
    /// value that does not parse leaves its name undefined, which GTK
    /// reports and styles as if the rule using it were absent.
    public func defineColorRules() -> (css: String, invalid: [String]) {
        let named = [
            ("term_bg", terminalBackground), ("term_fg", terminalForeground), ("accent", accent),
            ("added", added), ("removed", removed), ("sidebar_bg", sidebarBackground),
        ]
        var css = ""
        var invalid: [String] = []
        for (name, value) in named {
            var rgba = GdkRGBA()
            guard gdk_rgba_parse(&rgba, value) != 0, let text = gdk_rgba_to_string(&rgba) else {
                invalid.append(name)
                continue
            }
            css += "@define-color \(name) \(String(cString: text));\n"
            g_free(text)
        }
        return (css, invalid)
    }
}

/// The app's two style providers on one display.
///
/// - The static sheet: the app's own CSS, loaded once at startup.
/// - The colors: only `@define-color` rules, regenerated on every theme
///   change. Kept apart so a theme switch re-parses six lines, not the whole
///   sheet; GTK resolves a named color across all of a display's providers,
///   so the static sheet can use colors this one defines.
///
/// Both sit at `GTK_STYLE_PROVIDER_PRIORITY_APPLICATION`, above the theme
/// (libadwaita's sheet) and below the user's `gtk.css`.
///
/// GTK 4.6 has only `gtk_css_provider_load_from_data` (the string variant
/// is 4.12); parse errors come back from each load rather than going to
/// GTK's default warning, so the caller decides how loud to be.
///
/// Ownership: the providers live as long as this object; `remove()` takes
/// them off the display, and so does `deinit`.
///
/// Threading: main actor.
public final class StyleSheets {
    private let display: OpaquePointer
    private let staticProvider: UnsafeMutablePointer<GtkCssProvider>
    private let colorProvider: UnsafeMutablePointer<GtkCssProvider>
    private var isInstalled = true

    /// Installs two empty providers on `display`, the default display unless
    /// given. Nil when there is no display.
    public init?(display: OpaquePointer? = gdk_display_get_default()) {
        guard let display else { return nil }
        self.display = display
        staticProvider = gtk_css_provider_new()!
        colorProvider = gtk_css_provider_new()!
        for provider in [colorProvider, staticProvider] {
            gtk_style_context_add_provider_for_display(
                display, terminal_gtk_style_provider(provider), guint(GTK_STYLE_PROVIDER_PRIORITY_APPLICATION)
            )
        }
    }

    deinit {
        // Main actor in practice: the app keeps one for its whole life, and a
        // test drops its own on the main actor.
        MainActor.assumeIsolated { remove() }
        g_object_unref(staticProvider)
        g_object_unref(colorProvider)
    }

    /// Replaces the static sheet with `css`. Returns the parse errors, empty
    /// when it loaded cleanly; rules that did parse apply either way.
    @discardableResult
    public func loadStatic(_ css: String) -> [String] {
        load(css, into: staticProvider)
    }

    /// Replaces the color definitions. Returns parse errors, including a
    /// line per color whose value did not parse.
    @discardableResult
    public func apply(_ colors: ThemeColors) -> [String] {
        let rules = colors.defineColorRules()
        return rules.invalid.map { "@\($0): not a color" } + load(rules.css, into: colorProvider)
    }

    /// Takes both providers off the display. Idempotent.
    public func remove() {
        guard isInstalled else { return }
        isInstalled = false
        for provider in [colorProvider, staticProvider] {
            gtk_style_context_remove_provider_for_display(display, terminal_gtk_style_provider(provider))
        }
    }

    private func load(_ css: String, into provider: UnsafeMutablePointer<GtkCssProvider>) -> [String] {
        let errors = ErrorLog()
        // Connected only for this load: a handler pending is also what keeps
        // GTK from printing its own warning for each error.
        let thunk: @convention(c) (gpointer?, OpaquePointer?, UnsafePointer<GError>?, gpointer?) -> Void =
            parsingErrorThunk
        let handler: ParsingErrorHandler = { errors.messages.append($0) }
        let handlerID = GObjectSignal.connect(
            provider, "parsing-error", thunk: unsafeBitCast(thunk, to: GCallback.self), handler
        )
        gtk_css_provider_load_from_data(provider, css, -1)
        g_signal_handler_disconnect(provider, handlerID)
        return errors.messages
    }
}

/// One piece's own static CSS, put on the default display the first time
/// the piece builds a widget that needs it, so the piece looks right however
/// the app assembles its own sheet (`StyleSheets`).
///
/// Loaded with no `parsing-error` handler, so GTK reports a mistake in the
/// sheet as its usual warning — which the GTK tests' log watch fails on.
///
/// Ownership: the display holds the provider's only reference, for the life
/// of the process; nothing ever takes the sheet off again.
///
/// Threading: main actor.
public final class DisplayStyleSheet {
    private let css: String
    private var isInstalled = false

    public init(_ css: String) {
        self.css = css
    }

    /// Adds the sheet to the default display at application priority, the
    /// first time only. Does nothing, and tries again next time, while there
    /// is no display.
    public func installOnce() {
        guard !isInstalled, let display = gdk_display_get_default() else { return }
        isInstalled = true
        let provider = gtk_css_provider_new()!
        gtk_css_provider_load_from_data(provider, css, -1)
        gtk_style_context_add_provider_for_display(
            display, terminal_gtk_style_provider(provider), guint(GTK_STYLE_PROVIDER_PRIORITY_APPLICATION)
        )
        g_object_unref(provider)
    }
}

private typealias ParsingErrorHandler = @MainActor (_ message: String) -> Void

private final class ErrorLog {
    var messages: [String] = []
}

/// `GtkCssProvider::parsing-error`: the section is dropped, the message kept.
private nonisolated func parsingErrorThunk(
    _ provider: gpointer?, _ section: OpaquePointer?, _ error: UnsafePointer<GError>?, _ data: gpointer?
) {
    let message = error.flatMap { $0.pointee.message.map { String(cString: $0) } } ?? "unknown CSS error"
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: ParsingErrorHandler.self)(message)
    }
}
