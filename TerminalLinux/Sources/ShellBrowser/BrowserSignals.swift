//
//  BrowserSignals.swift
//  TerminalLinux
//

import CGtk
import GtkInterop

// WebKit's signals whose C shapes `GObjectSignal` has no thunk for. Each
// thunk has exactly its signal's signature with the user data last, and
// reads its closure back under the same type it was connected with
// (`GObjectSignal.connect(_:_:thunk:_:)`). The closures live as long as the
// connection; the thunks assert the main actor, where WebKit emits them.

enum BrowserSignal {
    typealias PolicyHandler = @MainActor (_ decision: gpointer?, _ type: UInt32) -> Bool
    typealias ContextMenuHandler = @MainActor (_ menu: gpointer?, _ hitTest: gpointer?) -> Bool
    typealias CreateHandler = @MainActor (_ action: gpointer?) -> Void
    typealias LoadChangedHandler = @MainActor (_ event: UInt32) -> Void
    /// The failed load's address and message as the thunk read them,
    /// bounded (`PageAddress`, `BrowserLoadFailure`): both may be a page's.
    typealias LoadFailedHandler = @MainActor (_ uri: PageAddress?, _ domain: UInt32, _ code: Int32, _ message: String) -> Bool
    typealias TLSFailedHandler = @MainActor (_ uri: PageAddress?) -> Bool
    typealias TerminatedHandler = @MainActor (_ reason: UInt32) -> Void
    typealias DecideDestinationHandler = @MainActor () -> Bool

    /// `WebKitWebView::decide-policy`: true once the decision is made.
    static func onDecidePolicy(_ view: gpointer, _ handler: @escaping PolicyHandler) {
        let thunk: @convention(c) (gpointer?, gpointer?, guint, gpointer?) -> gboolean = policyThunk
        GObjectSignal.connect(view, "decide-policy", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `WebKitWebView::context-menu` (6.0: no event argument): false shows
    /// the menu as the handler left it.
    static func onContextMenu(_ view: gpointer, _ handler: @escaping ContextMenuHandler) {
        let thunk: @convention(c) (gpointer?, gpointer?, gpointer?, gpointer?) -> gboolean = contextMenuThunk
        GObjectSignal.connect(view, "context-menu", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `WebKitWebView::create`. Always answers NULL: no page ever gets a
    /// web view of its own; the handler opens a tab if it decides to.
    static func onCreate(_ view: gpointer, _ handler: @escaping CreateHandler) {
        let thunk: @convention(c) (gpointer?, gpointer?, gpointer?) -> gpointer? = createThunk
        GObjectSignal.connect(view, "create", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `WebKitWebView::load-changed`.
    static func onLoadChanged(_ view: gpointer, _ handler: @escaping LoadChangedHandler) {
        let thunk: @convention(c) (gpointer?, guint, gpointer?) -> Void = loadChangedThunk
        GObjectSignal.connect(view, "load-changed", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `WebKitWebView::load-failed`: true stops WebKit's own error page.
    static func onLoadFailed(_ view: gpointer, _ handler: @escaping LoadFailedHandler) {
        let thunk: @convention(c) (gpointer?, guint, UnsafePointer<CChar>?, UnsafeMutablePointer<GError>?, gpointer?)
            -> gboolean = loadFailedThunk
        GObjectSignal.connect(view, "load-failed", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `WebKitWebView::load-failed-with-tls-errors`: true stops the default,
    /// which is `load-failed`.
    static func onTLSFailed(_ view: gpointer, _ handler: @escaping TLSFailedHandler) {
        let thunk: @convention(c) (gpointer?, UnsafePointer<CChar>?, gpointer?, guint, gpointer?) -> gboolean = tlsThunk
        GObjectSignal.connect(
            view, "load-failed-with-tls-errors", thunk: unsafeBitCast(thunk, to: GCallback.self), handler
        )
    }

    /// `WebKitWebView::web-process-terminated`.
    static func onTerminated(_ view: gpointer, _ handler: @escaping TerminatedHandler) {
        let thunk: @convention(c) (gpointer?, guint, gpointer?) -> Void = terminatedThunk
        GObjectSignal.connect(view, "web-process-terminated", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `WebKitDownload::decide-destination`: true once decided.
    static func onDecideDestination(_ download: gpointer, _ handler: @escaping DecideDestinationHandler) {
        let thunk: @convention(c) (gpointer?, UnsafePointer<CChar>?, gpointer?) -> gboolean = decideDestinationThunk
        GObjectSignal.connect(download, "decide-destination", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }
}

private nonisolated func policyThunk(_ view: gpointer?, _ decision: gpointer?, _ type: guint, _ data: gpointer?) -> gboolean {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: BrowserSignal.PolicyHandler.self)(decision, type) ? 1 : 0
    }
}

private nonisolated func contextMenuThunk(
    _ view: gpointer?, _ menu: gpointer?, _ hitTest: gpointer?, _ data: gpointer?
) -> gboolean {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: BrowserSignal.ContextMenuHandler.self)(menu, hitTest) ? 1 : 0
    }
}

private nonisolated func createThunk(_ view: gpointer?, _ action: gpointer?, _ data: gpointer?) -> gpointer? {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: BrowserSignal.CreateHandler.self)(action)
    }
    return nil
}

private nonisolated func loadChangedThunk(_ view: gpointer?, _ event: guint, _ data: gpointer?) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: BrowserSignal.LoadChangedHandler.self)(event)
    }
}

private nonisolated func loadFailedThunk(
    _ view: gpointer?, _ event: guint, _ uri: UnsafePointer<CChar>?, _ error: UnsafeMutablePointer<GError>?,
    _ data: gpointer?
) -> gboolean {
    MainActor.assumeIsolated {
        let handler = GObjectSignal.handler(data, as: BrowserSignal.LoadFailedHandler.self)
        // Read bounded, as every string a page chooses is: a page can make
        // a load fail on an address of megabytes, and the message may carry
        // it too.
        let message = BrowserLoadFailure.message(error?.pointee.message)
        return handler(PageAddress(reading: uri), error?.pointee.domain ?? 0, error?.pointee.code ?? 0, message) ? 1 : 0
    }
}

private nonisolated func tlsThunk(
    _ view: gpointer?, _ uri: UnsafePointer<CChar>?, _ certificate: gpointer?, _ errors: guint, _ data: gpointer?
) -> gboolean {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: BrowserSignal.TLSFailedHandler.self)(PageAddress(reading: uri)) ? 1 : 0
    }
}

private nonisolated func terminatedThunk(_ view: gpointer?, _ reason: guint, _ data: gpointer?) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: BrowserSignal.TerminatedHandler.self)(reason)
    }
}

private nonisolated func decideDestinationThunk(
    _ download: gpointer?, _ suggested: UnsafePointer<CChar>?, _ data: gpointer?
) -> gboolean {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: BrowserSignal.DecideDestinationHandler.self)() ? 1 : 0
    }
}
