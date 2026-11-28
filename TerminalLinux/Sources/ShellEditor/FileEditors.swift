//
//  FileEditors.swift
//  TerminalLinux
//
//  The wiring of terminal/FileViewerView.swift and terminal/EditorFind.swift
//  into terminal/TerminalManager.swift (`performFindAction`,
//  `saveSelectedFile`) and terminal/Project.swift (`confirmCloseUnsaved`) at
//  c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellInterfaces
import TerminalCore
import WorkspaceModel

/// The editor piece's one entry point: makes file panes, keeps what they
/// share — the terminal's font, colours generated from its theme for light
/// and dark, the wrap setting — and answers the workspace's editor hooks:
/// Find, Save, and the Save / Don't Save / Cancel prompt before an unsaved
/// file closes.
///
/// Ownership: the app keeps one for its whole life. It holds its live
/// surfaces weakly (their tabs own them) and the style manager's handler
/// weakly; the workspace's hooks hold it weakly.
///
/// Threading: main actor.
public final class FileEditors {
    /// The terminal's font and both palettes; applied to every editor on
    /// change.
    public var appearance: EditorAppearance {
        didSet { if appearance != oldValue { applyStyle() } }
    }

    /// Whether the editors draw the dark scheme: libadwaita's answer, kept
    /// up to date from the style manager. Settable so a check can switch it.
    public var isDark: Bool {
        didSet { if isDark != oldValue { applyStyle() } }
    }

    /// `editor.wrap-lines`.
    public private(set) var wrapLines: Bool

    /// The window the unsaved-changes prompt sits on.
    public var parentWindow: @MainActor () -> UnsafeMutablePointer<GtkWindow>? = { nil }

    private let schemes: EditorStyleSchemes
    private var surfaces: [WeakFileSurface] = []
    private var buffers: [WeakEditorBuffer] = []
    private var fontProvider: UnsafeMutablePointer<GtkCssProvider>?
    private var settingsObservation: AnyCancellable?

    /// - Parameters:
    ///   - styleDirectory: where the generated style schemes are written —
    ///     `AppPaths.cacheDirectory/editor-styles` in the app.
    ///   - settings: read for `editor.wrap-lines`, and followed.
    public init(appearance: EditorAppearance, styleDirectory: URL, settings: AppSettings? = nil) {
        gtk_source_init()
        self.appearance = appearance
        schemes = EditorStyleSchemes(directory: styleDirectory)
        wrapLines = settings?.wrapLines ?? false
        let styleManager = adw_style_manager_get_default()
        isDark = styleManager.map { adw_style_manager_get_dark($0) != 0 } ?? true
        if let styleManager {
            // Never disconnected: the style manager lives as long as the app
            // and the handler holds this weakly.
            GObjectSignal.onNotify(UnsafeMutableRawPointer(styleManager), property: "dark") { [weak self] in
                self?.isDark = adw_style_manager_get_dark(styleManager) != 0
            }
        }
        settingsObservation = settings?.$wrapLines.removeDuplicates().sink { [weak self] wraps in
            // `sink` runs before the setting is stored; the value is the new one.
            self?.wrapLines = wraps
            self?.liveSurfaces.forEach { $0.applySettings() }
        }
        installStyleSheet()
        applyStyle()
    }

    /// Every file pane made here and not closed yet.
    public var liveSurfaces: [FileSurface] { surfaces.compactMap(\.surface) }

    // MARK: - Surfaces and buffers

    /// The surface for `content` when it is a file, for the app's
    /// `PaneSurfaceFactory.makeSurface(for:)`; nil for anything else.
    public func makeSurface(for content: PaneContent) -> (any PaneSurfaceWidget)? {
        guard case .file(let file) = content else { return nil }
        return makeSurface(for: file)
    }

    public func makeSurface(for file: FileTab) -> FileSurface {
        let surface = FileSurface(file: file, editors: self)
        surfaces.removeAll { $0.surface == nil }
        surfaces.append(WeakFileSurface(surface))
        return surface
    }

    /// The source buffer of `document`, styled as every editor is — for the
    /// diff view's editable column, so it shares the file pane's text and
    /// undo history. Owned by the document; take a reference to keep it
    /// past it.
    public func sourceBuffer(for document: FileDocument) -> UnsafeMutablePointer<GtkSourceBuffer> {
        buffer(for: document).buffer
    }

    /// The editor's find bar over `buffer` — a diff column's — for the diff
    /// view, which puts it over the column as a file pane does.
    public func makeFindBar(for buffer: UnsafeMutablePointer<GtkSourceBuffer>) -> FindBarController {
        FindBarController(target: FindTarget(buffer: buffer))
    }

    func buffer(for document: FileDocument) -> EditorBuffer {
        let buffer = EditorBuffer.of(document)
        if !buffers.contains(where: { $0.buffer === buffer }) {
            buffers.removeAll { $0.buffer == nil }
            buffers.append(WeakEditorBuffer(buffer))
            buffer.apply(scheme: currentScheme)
        }
        return buffer
    }

    func surfaceClosed(_ surface: FileSurface) {
        surfaces.removeAll { $0.surface == nil || $0.surface === surface }
    }

    // MARK: - The workspace's hooks

    /// Sets the workspace's editor hooks: the editor-scope commands for the
    /// palette and menus, Find and Save routed to the focused file, and the
    /// unsaved-changes prompt. Call once, after the workspace exists.
    ///
    /// The diff view answers the same hooks for comparisons, so the app
    /// replaces `performEditorFind`, `saveEditorContent` and
    /// `confirmUnsavedClose` after this call, routing a file pane to
    /// `performFind`, `save` and `confirmClose` here.
    public func install(on workspace: Workspace) {
        workspace.performEditorFind = { [weak self] content, action in _ = self?.performFind(content, action) }
        workspace.saveEditorContent = { [weak self] content in _ = self?.save(content) }
        workspace.confirmUnsavedClose = { [weak self] content in await self?.confirmClose(content) ?? false }
        workspace.setHook({ $0.saveSelectedFile() }, for: .save)
        workspace.setHook({ $0.performFindAction(.show) }, for: .editorFind)
        workspace.setHook({ $0.performFindAction(.replace) }, for: .editorFindAndReplace)
        workspace.setHook({ $0.performFindAction(.next) }, for: .editorFindNext)
        workspace.setHook({ $0.performFindAction(.previous) }, for: .editorFindPrevious)
    }

    /// Runs a Find action in a file pane. False for anything else.
    @discardableResult
    public func performFind(_ content: PaneContent, _ action: FindAction) -> Bool {
        guard case .file(let file) = content, let surface = file.surface as? FileSurface else { return false }
        surface.perform(action)
        return true
    }

    /// Saves a file pane. Nil for anything else; otherwise whether the text
    /// is on disk — a refused or failed save shows its bar.
    @discardableResult
    public func save(_ content: PaneContent) -> Bool? {
        guard case .file(let file) = content else { return nil }
        if let surface = file.surface as? FileSurface { return surface.save() }
        (file.document.editorBuffer as? EditorBuffer)?.refreshDirtyState()
        return file.document.save()
    }

    /// Asks whether to save a file pane's unsaved edits before it closes, as
    /// macOS does: true to close it — saved, or with Don't Save — and false
    /// to keep it, for Cancel or a save that did not go through (its bar
    /// says why). Nil for content with no document — a terminal, a browser.
    /// Over `parentWindow()`.
    public func confirmClose(_ content: PaneContent) async -> Bool? {
        await confirmClose(content, parent: parentWindow())
    }

    /// `confirmClose(_:)` over `parent`: the window of the workspace the
    /// file is in, which an app of several windows passes with the request
    /// rather than leaving to a process-wide `parentWindow`.
    ///
    /// The same prompt for a diff's or a comparison's right column, which is
    /// a file like any other. Several panes share one document and a close
    /// asks once for it, through whichever pane it found first; so Save goes
    /// through the document, never the pane, and does the same whichever
    /// that was. A remote working-tree column is read-only, yet the edits it
    /// shows are an editor tab's, and Save must still write them.
    public func confirmClose(_ content: PaneContent, parent: UnsafeMutablePointer<GtkWindow>?) async -> Bool? {
        guard let (document, name) = Self.editedDocument(of: content) else { return nil }
        (document.editorBuffer as? EditorBuffer)?.refreshDirtyState()
        guard document.isDirty else { return true }
        let answer = await Dialogs.confirm(
            parent: parent, title: EditorText.saveChangesTitle(name), body: EditorText.saveChangesBody,
            buttons: Self.closeButtons, type: GTK_MESSAGE_WARNING
        )
        return await resolveClose(content, answer: answer)
    }

    /// The document a close prompt is about, and the name it asks by.
    private static func editedDocument(of content: PaneContent) -> (FileDocument, String)? {
        switch content {
        case .file(let file): (file.document, file.name)
        case .diff(let compare), .compare(let compare): (compare.document, compare.name)
        case .session, .browser: nil
        }
    }

    /// GNOME's order: the way out first, the expected answer last.
    static var closeButtons: [DialogButton] {
        [
            DialogButton(EditorText.cancel, role: .cancel),
            DialogButton(EditorText.dontSave, role: .destructive),
            DialogButton(EditorText.save, role: .suggested, isDefault: true),
        ]
    }

    /// What an answer to the prompt does: the index into `closeButtons`, or
    /// nil when the dialog went away unanswered. Save waits for the text to
    /// be on disk — a file on another host is written by a round trip that
    /// lands after `save()` returns — and the pane closes once it is, and
    /// stays, its bar saying why, when it is not.
    func resolveClose(_ content: PaneContent, answer: Int?) async -> Bool {
        switch answer {
        case 2:
            guard let (document, _) = Self.editedDocument(of: content) else { return false }
            (document.editorBuffer as? EditorBuffer)?.refreshDirtyState()
            return await document.saveAndWait()
        case 1: return true
        default: return false
        }
    }

    // MARK: - Style

    private var currentScheme: OpaquePointer? {
        schemes.scheme(for: appearance.colors(dark: isDark), dark: isDark)
    }

    /// The style scheme's ID now in use, for checks.
    public var currentSchemeID: String? {
        guard let scheme = currentScheme, let id = gtk_source_style_scheme_get_id(scheme) else { return nil }
        return String(cString: id)
    }

    private func applyStyle() {
        let scheme = currentScheme
        buffers.removeAll { $0.buffer == nil }
        for entry in buffers { entry.buffer?.apply(scheme: scheme) }
        if let fontProvider {
            gtk_css_provider_load_from_data(
                fontProvider, EditorFontStyle.css(family: appearance.fontFamily, size: appearance.fontSize), -1
            )
        }
    }

    /// The font rule and the bars' look, on a display-wide provider above
    /// the theme's, regenerated as the font changes.
    private func installStyleSheet() {
        guard let display = gdk_display_get_default() else { return }
        let fonts = gtk_css_provider_new()!
        gtk_style_context_add_provider_for_display(
            display, terminal_gtk_style_provider(fonts), guint(GTK_STYLE_PROVIDER_PRIORITY_APPLICATION)
        )
        fontProvider = fonts
        let bars = gtk_css_provider_new()!
        gtk_css_provider_load_from_data(bars, FileSurface.css, -1)
        gtk_style_context_add_provider_for_display(
            display, terminal_gtk_style_provider(bars), guint(GTK_STYLE_PROVIDER_PRIORITY_APPLICATION)
        )
        // The display keeps its own reference for the life of the process.
        g_object_unref(bars)
    }
}

private final class WeakFileSurface {
    weak var surface: FileSurface?

    init(_ surface: FileSurface) {
        self.surface = surface
    }
}

private final class WeakEditorBuffer {
    weak var buffer: EditorBuffer?

    init(_ buffer: EditorBuffer) {
        self.buffer = buffer
    }
}
