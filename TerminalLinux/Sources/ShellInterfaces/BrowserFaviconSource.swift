//
//  BrowserFaviconSource.swift
//  TerminalLinux
//

import CGtk

/// A browser pane's page icon, for the pieces that show a browser by its
/// icon — the tab strip, the pane header, the switcher — without importing
/// the browser. A surface that has one adopts this; a reader asks
/// `BrowserTab.surface as? BrowserFaviconSource` again whenever the tab's
/// `faviconRevision` changes.
public protocol BrowserFaviconSource: AnyObject {
    /// The page's icon — a `GdkTexture`, which is also a `GIcon` and a
    /// `GdkPaintable` — or nil while it has none, or one too large to be an
    /// icon. Owned by the web view: take a reference to keep it.
    var favicon: OpaquePointer? { get }
}
