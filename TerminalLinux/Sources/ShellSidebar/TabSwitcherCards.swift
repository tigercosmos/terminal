//
//  TabSwitcherCards.swift
//  TerminalLinux
//
//  The cards of terminal/TabSwitcherView.swift (`TabSwitcherCard`,
//  `TabThumbnail`, `TabPaneThumbnail`, `TabSwitcherLayout`) at c8401e4.
//

import CGtk
import CGtkSupport
import FileIconsGtk
import Foundation
import GtkInterop
import ShellInterfaces
import TerminalCore
import WorkspaceModel

/// The switcher's measurements, CSS classes and stylesheet: macOS's
/// `TabSwitcherLayout`, in pixels for its points.
enum TabSwitcherStyle {
    static let cardWidth: Int32 = 194
    static let cardHeight: Int32 = 169
    static let previewWidth: Int32 = 176
    static let previewHeight: Int32 = 119
    static let gridInset: Int32 = 8
    static let titleHeight: Int32 = 18
    /// Between the panes of a thumbnail.
    static let thumbnailGap: CGFloat = 2
    /// Around a pane's preview inside its tile.
    static let previewInset: Int32 = 5
    static let maxColumns = 5

    static let switcher = "terminal-tab-switcher"
    static let card = "terminal-tab-switcher-card"
    static let thumbnail = "terminal-tab-switcher-thumbnail"
    static let pane = "terminal-tab-switcher-pane"
    static let text = "terminal-tab-switcher-text"
    static let diffText = "terminal-tab-switcher-diff"
    static let diffOld = "terminal-tab-switcher-diff-old"
    static let diffNew = "terminal-tab-switcher-diff-new"
    static let paneIcon = "terminal-tab-switcher-pane-icon"
    static let paneTitle = "terminal-tab-switcher-pane-title"
    static let paneDetail = "terminal-tab-switcher-pane-detail"
    static let title = "terminal-tab-switcher-title"
    static let titleIcon = "terminal-tab-switcher-title-icon"
    static let dirtyDot = "terminal-tab-switcher-dirty"

    /// The cards over the popover's own background, which follows the
    /// app's appearance as macOS's container does. A highlighted card is a
    /// tint of the text colour, which reads in both themes; a thumbnail is
    /// drawn in the terminal theme's colours (`@term_bg`, `@term_fg`, from
    /// the app's colour provider — undefined, a rule using them is skipped)
    /// with a faint border, as on macOS. Sizes are macOS's points as pixels.
    static let styleSheet = """
    .\(switcher) { padding: \(gridInset)px; }
    .\(switcher) flowboxchild { padding: 0; border-radius: 16px; }
    .\(switcher) flowboxchild:selected { background-color: alpha(currentColor, 0.14); color: inherit; }
    .\(card) { padding: 9px 9px 14px 9px; }
    .\(thumbnail) {
        border-radius: 12px;
        border: 1px solid alpha(currentColor, 0.16);
        background-color: @term_bg;
    }
    .\(pane) { background-color: @term_bg; color: @term_fg; }
    .\(text) { font-family: monospace; font-size: 5.2px; }
    .\(diffText) { font-family: monospace; font-size: 4.5px; }
    .\(diffOld) { color: alpha(@error_color, 0.76); background-color: alpha(@error_color, 0.07); }
    .\(diffNew) { color: alpha(@success_color, 0.76); background-color: alpha(@success_color, 0.07); }
    .\(paneIcon) { color: @accent_color; }
    .\(paneTitle) { font-size: 8px; font-weight: 500; }
    .\(paneDetail) { font-family: monospace; font-size: 5.5px; opacity: 0.55; }
    .\(title) { font-size: 14px; font-weight: 500; }
    .\(switcher) flowboxchild:not(:selected) .\(title),
    .\(switcher) flowboxchild:not(:selected) .\(titleIcon) { opacity: 0.82; }
    .\(dirtyDot) {
        min-width: 6px; min-height: 6px; border-radius: 3px;
        background-color: alpha(currentColor, 0.55);
    }
    """

    /// `styleSheet` on the default display, as the split layout's own sheet is.
    static let sheet = DisplayStyleSheet(styleSheet)

    /// macOS's grid: as many cards a row as fit `available` pixels beside
    /// the overlay's margins, at most five and at most one per tab.
    static func columns(count: Int, available: Int32) -> Int {
        let usable = max(cardWidth, available - 44 - gridInset * 2)
        return min(maxColumns, max(1, min(count, Int(usable / cardWidth))))
    }

    /// The grid's height: every row, or as many as fit `available` pixels
    /// less the overlay's margin — the rest scroll — and never under a row.
    static func gridHeight(count: Int, columns: Int, available: Int32) -> Int32 {
        let rows = Int32((count + columns - 1) / max(columns, 1))
        let content = rows * cardHeight + gridInset * 2
        return min(content, max(cardHeight + gridInset * 2, available - 44))
    }
}

/// What one card shows: compared before the cards are rebuilt, so a model
/// change that leaves every card as it was rebuilds nothing.
struct TabCard: Equatable {
    let tabID: UUID
    let title: String
    let accessibleLabel: String
    let icon: CardIcon
    let isDirty: Bool
    /// The thumbnail's tiles: each pane shown and its frame.
    let tiles: [Tile]

    struct Tile: Equatable {
        let contentID: UUID
        let frame: CGRect
    }

    /// The title's icon: a themed icon, the file-type icon of the file at a
    /// path, as macOS draws a file's own icon, or a browser's page icon (a
    /// `GdkTexture`, the web view's), as macOS's card shows it.
    enum CardIcon: Equatable {
        case named(String)
        case file(path: String)
        case favicon(OpaquePointer)
    }

    /// The card for `tab`, at `index` in the strip: macOS's — the tab's
    /// title or "Tab N", the focused content's icon and unsaved dot, and
    /// the split tree's geometry, or the focused pane alone while zoomed.
    init(tab: PaneTab, index: Int) {
        tabID = tab.id
        // Shown, never raw: a program picks its terminal's title.
        let shown = tab.shownTitle
        title = shown ?? SidebarText.tabNumber(index + 1)
        accessibleLabel = SidebarText.tabAccessibilityLabel(index + 1, shown ?? SidebarText.untitled)
        icon = Self.icon(for: tab.focusedContent)
        isDirty = tab.focusedContent?.isDirty == true
        let bounds = CGRect(
            x: 0, y: 0,
            width: CGFloat(TabSwitcherStyle.previewWidth - 2), height: CGFloat(TabSwitcherStyle.previewHeight - 2)
        )
        let node: PaneNode = tab.isZoomed ? tab.focusedPane.map(PaneNode.pane) ?? tab.layout : tab.layout
        tiles = node.geometry(in: bounds, gap: TabSwitcherStyle.thumbnailGap).panes.map {
            Tile(contentID: $0.pane.content.id, frame: $0.frame)
        }
    }

    /// A file's or a diff's own icon; a comparison keeps its symbol, as on
    /// macOS, since it spans a whole tree.
    static func icon(for content: PaneContent?) -> CardIcon {
        if let path = content?.fileIconPath { return .file(path: path) }
        if case .compare = content { return .named(ContentKind.compare.iconName) }
        if case .browser(let browser) = content {
            if let favicon = (browser.surface as? BrowserFaviconSource)?.favicon { return .favicon(favicon) }
            return .named(ContentKind.browser.iconName)
        }
        return .named(ContentKind.terminal.iconName)
    }
}

/// One tab's card: its layout thumbnail over its icon, title and unsaved
/// dot. The macOS `TabSwitcherCard`.
///
/// Ownership: the switcher's flow box owns `widget` and everything in it;
/// the switcher keeps this object for exactly as long as the widget is
/// there (`TabSwitcher.fillCards`), and it keeps non-owning pointers.
final class TabSwitcherCard {
    let card: TabCard
    let widget: UnsafeMutablePointer<GtkWidget>
    let thumbnail: UnsafeMutablePointer<GtkWidget>
    let titleLabel: UnsafeMutablePointer<GtkWidget>
    /// Each terminal tile, by session ID, to fill in as its text arrives.
    private(set) var terminals: [UUID: PanePreview] = [:]

    /// `previews` holds the terminals' text as last read, by session ID.
    init(card: TabCard, tab: PaneTab, previews: [UUID: String]) {
        self.card = card
        let layout = ThumbnailLayout()
        thumbnail = Container.make(layout: layout)
        Widgets.addClasses(thumbnail, [TabSwitcherStyle.thumbnail])
        gtk_widget_set_overflow(thumbnail, GTK_OVERFLOW_HIDDEN)
        gtk_widget_set_halign(thumbnail, GTK_ALIGN_START)

        let contents = Dictionary(tab.allContents.map { ($0.id, $0) }) { first, _ in first }
        for tile in card.tiles {
            guard let content = contents[tile.contentID] else { continue }
            let preview = PanePreview(content: content, terminalText: content.sessionID.flatMap { previews[$0] })
            if let sessionID = content.sessionID { terminals[sessionID] = preview }
            Container.append(preview.widget, to: thumbnail)
            layout.frames.append(tile.frame)
        }

        let icon: UnsafeMutablePointer<GtkWidget>
        switch card.icon {
        case .named(let name):
            icon = gtk_image_new_from_icon_name(name)!
        case .file(let path):
            icon = FileTypeIcon.image(forPath: path, size: 16)
        case .favicon(let texture):
            icon = gtk_image_new_from_paintable(terminal_gdk_paintable(UnsafeMutableRawPointer(texture)))!
        }
        gtk_image_set_pixel_size(terminal_gtk_image(icon), 16)
        Widgets.addClasses(icon, [TabSwitcherStyle.titleIcon])
        titleLabel = Widgets.label(card.title, classes: [TabSwitcherStyle.title])
        gtk_widget_set_hexpand(titleLabel, 1)
        // Natural width no wider than the thumbnail: the title ellipsizes
        // rather than widening every card of the grid.
        gtk_label_set_max_width_chars(terminal_gtk_label(titleLabel), 1)
        var row = [icon, titleLabel]
        if card.isDirty {
            let dot = Widgets.box(GTK_ORIENTATION_HORIZONTAL, classes: [TabSwitcherStyle.dirtyDot])
            gtk_widget_set_valign(dot, GTK_ALIGN_CENTER)
            Widgets.setAccessibleLabel(dot, SidebarText.unsavedChanges)
            row.append(dot)
        }
        let titleRow = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 8, row)
        gtk_widget_set_size_request(titleRow, -1, TabSwitcherStyle.titleHeight)

        // 9 + 119 + 9 + 18 + 14 by 9 + 176 + 9: macOS's 194 × 169 card,
        // from the thumbnail, the title row, the spacing and the padding.
        widget = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 9, [thumbnail, titleRow], classes: [TabSwitcherStyle.card])
    }

    /// A terminal's text was read: its tile shows it, if this card has it.
    func showTerminalText(_ text: String, for sessionID: UUID) {
        terminals[sessionID]?.showTerminalText(text)
    }
}

/// One tile of a thumbnail: a pane's content in miniature, as macOS's
/// `TabPaneThumbnail` draws it — a terminal's last lines, a file's text
/// around its caret, a comparison's two sides; a terminal with no text
/// yet, or a file with no text to show, its icon and name.
///
/// Every piece of text is a plain label, never markup: a terminal's screen
/// and a file are untrusted, and `TabSwitcherPreview` has bounded and
/// cleaned them before they get here.
final class PanePreview {
    let widget: UnsafeMutablePointer<GtkWidget>
    /// The text label of a terminal or file tile, once it has text.
    private(set) var textLabel: UnsafeMutablePointer<GtkWidget>?
    private let content: PaneContent
    /// A terminal tile's layout: its placeholder centred, its text pinned
    /// to the bottom, where a prompt is.
    private var terminalLayout: PreviewLayout?

    init(content: PaneContent, terminalText: String?) {
        self.content = content
        switch content {
        case .session(let session):
            let layout = PreviewLayout(anchor: .center, inset: TabSwitcherStyle.previewInset)
            widget = Self.tile(layout)
            terminalLayout = layout
            if let terminalText, !terminalText.isEmpty {
                showTerminalText(terminalText)
            } else {
                let directory = session.workingDirectory.map(TabSwitcherPreview.line) ?? ""
                Container.append(Self.placeholder(
                    icon: gtk_image_new_from_icon_name(ContentKind.terminal.iconName)!,
                    // As the card's own title shows it.
                    title: session.shownTitle, detail: directory
                ), to: widget)
            }
        case .file(let file):
            if case .text = file.document.content {
                widget = Self.tile(.topLeading)
                let text = TabSwitcherPreview.excerpt(
                    Self.currentText(of: file.document), aroundUTF16: file.editorState?.selectionLocation
                )
                let label = Self.textLabel(text, classes: [TabSwitcherStyle.text])
                Container.append(label, to: widget)
                textLabel = label
            } else {
                widget = Self.tile(.center)
                let reason: String
                if case .unavailable(let why) = file.document.content { reason = TabSwitcherPreview.line(why) } else { reason = "" }
                let icon = FileTypeIcon.image(forPath: file.path, size: 17)
                Container.append(Self.placeholder(icon: icon, title: TabSwitcherPreview.line(file.name), detail: reason), to: widget)
            }
        case .browser(let browser):
            // macOS's `BrowserTabSwitcherPreview`: the page's icon, its
            // title and its address — no picture of the page.
            widget = Self.tile(.center)
            let favicon = (browser.surface as? BrowserFaviconSource)?.favicon
            let icon = favicon.map { gtk_image_new_from_paintable(terminal_gdk_paintable(UnsafeMutableRawPointer($0)))! }
                ?? gtk_image_new_from_icon_name(ContentKind.browser.iconName)!
            Container.append(Self.placeholder(
                icon: icon, title: TabSwitcherPreview.line(browser.title),
                detail: TabSwitcherPreview.line(browser.urlString)
            ), to: widget)
        case .diff(let compare), .compare(let compare):
            // macOS's two columns: the older side on the left, the newer on
            // the right.
            let columns = ColumnsLayout()
            widget = Container.make(layout: columns)
            Widgets.addClasses(widget, [TabSwitcherStyle.pane])
            gtk_widget_set_overflow(widget, GTK_OVERFLOW_HIDDEN)
            for (text, side) in [
                (compare.baseText, TabSwitcherStyle.diffOld),
                (Self.currentText(of: compare.document), TabSwitcherStyle.diffNew),
            ] {
                let column = Self.tile(.topLeading, inset: 4)
                Widgets.addClasses(column, [side])
                let label = Self.textLabel(TabSwitcherPreview.excerpt(text, aroundUTF16: nil), classes: [TabSwitcherStyle.diffText])
                Container.append(label, to: column)
                Container.append(column, to: widget)
            }
        }
    }

    /// A terminal's text arrived, or changed: it takes the tile's place.
    func showTerminalText(_ text: String) {
        guard case .session = content else { return }
        if let textLabel {
            gtk_label_set_text(terminal_gtk_label(textLabel), text)
            return
        }
        for child in Container.children(of: widget) { Container.remove(child) }
        terminalLayout?.anchor = .bottomLeading
        let label = Self.textLabel(text, classes: [TabSwitcherStyle.text])
        Container.append(label, to: widget)
        textLabel = label
    }

    /// The text as the user sees it, without copying a whole editor buffer
    /// out when nothing is unsaved: then it is the text last read or saved.
    private static func currentText(of document: FileDocument) -> String {
        document.isDirty ? document.text : document.savedText
    }

    private static func tile(_ anchor: PreviewLayout.Anchor, inset: Int32 = TabSwitcherStyle.previewInset) -> UnsafeMutablePointer<GtkWidget> {
        tile(PreviewLayout(anchor: anchor, inset: inset))
    }

    private static func tile(_ layout: PreviewLayout) -> UnsafeMutablePointer<GtkWidget> {
        let tile = Container.make(layout: layout)
        Widgets.addClasses(tile, [TabSwitcherStyle.pane])
        gtk_widget_set_overflow(tile, GTK_OVERFLOW_HIDDEN)
        return tile
    }

    /// Several lines, never wrapped or cut by the label: the tile clips.
    private static func textLabel(_ text: String, classes: [String]) -> UnsafeMutablePointer<GtkWidget> {
        let label = gtk_label_new(nil)!
        gtk_label_set_text(terminal_gtk_label(label), text)
        gtk_label_set_xalign(terminal_gtk_label(label), 0)
        gtk_label_set_yalign(terminal_gtk_label(label), 0)
        Widgets.addClasses(label, classes)
        return label
    }

    /// The icon, the name, and a line under it, centred: macOS's tile for a
    /// terminal with no text yet, or a file with nothing to show.
    private static func placeholder(
        icon: UnsafeMutablePointer<GtkWidget>, title: String, detail: String
    ) -> UnsafeMutablePointer<GtkWidget> {
        gtk_image_set_pixel_size(terminal_gtk_image(icon), 17)
        Widgets.addClasses(icon, [TabSwitcherStyle.paneIcon])
        var children = [icon, Widgets.label(title, classes: [TabSwitcherStyle.paneTitle], xalign: 0.5)]
        if !detail.isEmpty {
            let line = Widgets.label(detail, classes: [TabSwitcherStyle.paneDetail], xalign: 0.5)
            gtk_label_set_ellipsize(terminal_gtk_label(line), PANGO_ELLIPSIZE_MIDDLE)
            children.append(line)
        }
        let box = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 4, children)
        // As wide as the tile, at most: the name and the line ellipsize.
        for child in children.dropFirst() { gtk_label_set_max_width_chars(terminal_gtk_label(child), 1) }
        return box
    }
}

// MARK: - Layouts

/// Places a thumbnail's tiles at their frames in the split tree's geometry,
/// and asks for exactly the thumbnail's size.
private final class ThumbnailLayout: ContainerLayout {
    /// One per child, in order.
    var frames: [CGRect] = []

    func measure(
        _ container: UnsafeMutablePointer<GtkWidget>, orientation: GtkOrientation, forSize: Int32
    ) -> (minimum: Int32, natural: Int32) {
        // Inside the 1-pixel border, which GTK adds around this.
        let size = orientation == GTK_ORIENTATION_HORIZONTAL
            ? TabSwitcherStyle.previewWidth - 2 : TabSwitcherStyle.previewHeight - 2
        return (size, size)
    }

    func allocate(_ container: UnsafeMutablePointer<GtkWidget>, width: Int32, height: Int32, baseline: Int32) {
        for (child, frame) in zip(Container.children(of: container), frames) {
            var minimum: Int32 = 0
            var natural: Int32 = 0
            gtk_widget_measure(child, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, &natural, nil, nil)
            gtk_widget_measure(child, GTK_ORIENTATION_VERTICAL, -1, &minimum, &natural, nil, nil)
            let minX = Int32(frame.minX.rounded())
            let minY = Int32(frame.minY.rounded())
            var allocation = GtkAllocation(
                x: minX, y: minY,
                width: max(0, Int32(frame.maxX.rounded()) - minX), height: max(0, Int32(frame.maxY.rounded()) - minY)
            )
            gtk_widget_size_allocate(child, &allocation, -1)
        }
    }
}

/// Lays its one child out at the child's own natural size — never smaller,
/// so GTK has nothing to warn about — pinned to a corner or the centre, and
/// asks for no space itself: what does not fit is clipped by the tile
/// (`overflow: hidden`), as macOS clips its miniature text.
final class PreviewLayout: ContainerLayout {
    enum Anchor { case topLeading, bottomLeading, center }

    var anchor: Anchor
    let inset: Int32

    init(anchor: Anchor, inset: Int32) {
        self.anchor = anchor
        self.inset = inset
    }

    func measure(
        _ container: UnsafeMutablePointer<GtkWidget>, orientation: GtkOrientation, forSize: Int32
    ) -> (minimum: Int32, natural: Int32) {
        (0, 0)
    }

    func allocate(_ container: UnsafeMutablePointer<GtkWidget>, width: Int32, height: Int32, baseline: Int32) {
        for child in Container.children(of: container) where gtk_widget_should_layout(child) != 0 {
            var minimum: Int32 = 0
            var childWidth: Int32 = 0
            var childHeight: Int32 = 0
            gtk_widget_measure(child, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, &childWidth, nil, nil)
            // A centred child takes the tile's width, so its labels centre
            // and ellipsize in it; text runs on past the edge, clipped.
            if anchor == .center { childWidth = max(minimum, width - 2 * inset) }
            gtk_widget_measure(child, GTK_ORIENTATION_VERTICAL, childWidth, &minimum, &childHeight, nil, nil)
            var allocation = GtkAllocation(x: inset, y: inset, width: childWidth, height: childHeight)
            switch anchor {
            case .topLeading: break
            case .bottomLeading: allocation.y = height - inset - childHeight
            case .center:
                allocation.x = (width - childWidth) / 2
                allocation.y = (height - childHeight) / 2
            }
            gtk_widget_size_allocate(child, &allocation, -1)
        }
    }
}

/// Two children side by side, each half the width, one pixel apart: a
/// comparison's two sides.
private final class ColumnsLayout: ContainerLayout {
    func measure(
        _ container: UnsafeMutablePointer<GtkWidget>, orientation: GtkOrientation, forSize: Int32
    ) -> (minimum: Int32, natural: Int32) {
        (0, 0)
    }

    func allocate(_ container: UnsafeMutablePointer<GtkWidget>, width: Int32, height: Int32, baseline: Int32) {
        let half = max(0, (width - 1) / 2)
        for (index, child) in Container.children(of: container).enumerated() {
            var minimum: Int32 = 0
            var natural: Int32 = 0
            gtk_widget_measure(child, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, &natural, nil, nil)
            gtk_widget_measure(child, GTK_ORIENTATION_VERTICAL, -1, &minimum, &natural, nil, nil)
            var allocation = GtkAllocation(x: index == 0 ? 0 : width - half, y: 0, width: half, height: height)
            gtk_widget_size_allocate(child, &allocation, -1)
        }
    }
}

// MARK: - Text

/// What a card's text may be. A terminal's screen is the program's to fill
/// and a file is anyone's, so both are untrusted: bounded in lines and
/// columns before anything splits them, and every character a label could
/// misread — control characters and the line and paragraph separators made a
/// space, the bidirectional overrides that would reorder what follows
/// removed (TerminalCore's `UntrustedText.plainLine`). Shown as plain text
/// only, never markup.
enum TabSwitcherPreview {
    /// macOS's bounds for a terminal's preview.
    static let terminalLines = 28
    static let terminalColumns = 140
    /// And for a file's or a comparison's excerpt.
    static let excerptLines = 26
    static let excerptColumns = 120

    /// A terminal's visible text as its tile shows it: the last
    /// `terminalLines` lines, each cut at `terminalColumns` characters,
    /// with the blank lines below the prompt dropped.
    static func terminalText(_ raw: String) -> String {
        // The callback's bounds are not this function's to trust: only the
        // tail can be shown, so only the tail is split. Counted in scalars,
        // not characters: one character can be a base letter under millions
        // of combining marks, and a bound in characters would keep it all.
        let limit = (terminalColumns + 1) * terminalLines * 4
        let tail = UntrustedText.suffix(raw, maxScalars: limit)
        var lines = lines(of: tail).map { cleaned(columns($0, terminalColumns)) }
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
        return lines.suffix(terminalLines).joined(separator: "\n")
    }

    /// macOS's `textExcerpt`: the text around the caret — from a little
    /// before it, starting at a line — or from the top, bounded in UTF-16
    /// units before it is split so a file of megabytes costs no more than a
    /// small one.
    static func excerpt(_ text: String, aroundUTF16 location: Int?) -> String {
        let source = text as NSString
        guard source.length > 0 else { return "" }
        let center = min(max(0, location ?? 0), source.length)
        var start = max(0, center - (location == nil ? 0 : 1_200))
        var end = min(source.length, start + excerptUTF16Units)
        // Never inside a surrogate pair at either end — and no further: the
        // composed-sequence range would widen to a whole cluster, which a
        // file can make as long as itself.
        if start > 0, start < source.length, UTF16.isTrailSurrogate(source.character(at: start)) { start += 1 }
        if end < source.length, end > start, UTF16.isLeadSurrogate(source.character(at: end - 1)) { end -= 1 }
        guard end > start else { return "" }
        var sample = source.substring(with: NSRange(location: start, length: end - start))
        if start > 0, let newline = sample.firstIndex(of: "\n") {
            sample.removeSubrange(...newline)
        }
        return lines(of: sample).prefix(excerptLines)
            .map { cleaned(columns($0, excerptColumns)) }
            .joined(separator: "\n")
    }

    /// The most of a file a tile's excerpt is cut from, in UTF-16 units.
    static let excerptUTF16Units = 7_000

    /// The first `count` characters of `line`, and at most four scalars a
    /// column: a character's combining marks beyond that are dropped, so a
    /// line's cost is bounded by its width, not by what one character holds.
    private static func columns(_ line: Substring, _ count: Int) -> String {
        String(UntrustedText.prefix(String(line), maxScalars: count * 4).prefix(count))
    }

    /// One line, for a name or a directory under a tile's icon: 200
    /// characters, bounded in scalars as a column is.
    static func line(_ text: String) -> String {
        cleaned(columns(text[...], 200))
    }

    private static func lines(of text: String) -> [Substring] {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
    }

    private static func cleaned(_ text: String) -> String {
        UntrustedText.plainLine(text)
    }
}

/// A file's icon, `size` points square: its coloured Material icon, as
/// macOS draws it (`FileIconsGtk`). Where those cannot be drawn, the icon the
/// desktop shows for a file of its name, as the Files panel falls back to:
/// shared-mime-info's type for the name alone — the file is never opened —
/// and the icon theme's symbolic icon for it.
enum FileTypeIcon {
    static func image(forPath path: String, size: Int32) -> UnsafeMutablePointer<GtkWidget> {
        let image = gtk_image_new_from_icon_name(ContentKind.file.iconName)!
        gtk_image_set_pixel_size(terminal_gtk_image(image), size)
        if FileTypeIconImage.show(path: path, size: size, in: image) { return image }
        var uncertain: gboolean = 0
        guard let type = g_content_type_guess((path as NSString).lastPathComponent, nil, 0, &uncertain) else { return image }
        defer { g_free(type) }
        guard let icon = g_content_type_get_symbolic_icon(type) else { return image }
        defer { g_object_unref(UnsafeMutableRawPointer(icon)) }
        gtk_image_set_from_gicon(terminal_gtk_image(image), icon)
        return image
    }
}

private extension PaneContent {
    var sessionID: UUID? {
        if case .session(let session) = self { return session.id }
        return nil
    }
}
