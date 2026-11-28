//
//  InfoRows.swift
//  TerminalLinux
//
//  The rows of terminal/RightSidebarView.swift (`GitSectionHeader` as the
//  Info panel uses it, `directoryGroup`, `InfoProcessRow`, `InfoPortRow`)
//  at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellPanels
import TerminalCore
import WorkspaceModel

/// A collapsible section: a header button — chevron, title, count — over a
/// body. macOS's `GitSectionHeader` with no bulk actions, as Info uses it.
///
/// Ownership: `header` owns this object; closures capture it weakly.
final class InfoSection {
    let header: UnsafeMutablePointer<GtkWidget>
    let body: UnsafeMutablePointer<GtkWidget>
    private let chevron: UnsafeMutablePointer<GtkWidget>
    private let titleLabel: UnsafeMutablePointer<GtkWidget>
    private let countLabel: UnsafeMutablePointer<GtkWidget>
    private(set) var title = ""
    private(set) var count: Int?
    private(set) var isCollapsed = false {
        didSet { render() }
    }

    init(body: UnsafeMutablePointer<GtkWidget>) {
        self.body = body
        chevron = gtk_image_new_from_icon_name("pan-down-symbolic")!
        titleLabel = Widgets.label("", classes: [InfoStyle.sectionTitle])
        let spacer = Widgets.box(GTK_ORIENTATION_HORIZONTAL)
        gtk_widget_set_hexpand(spacer, 1)
        countLabel = Widgets.label("", classes: [InfoStyle.count, CSSClass.numeric], xalign: 0.5)
        gtk_label_set_ellipsize(terminal_gtk_label(countLabel), PANGO_ELLIPSIZE_NONE)
        gtk_widget_set_valign(countLabel, GTK_ALIGN_CENTER)
        let content = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 4, [chevron, titleLabel, spacer, countLabel])
        header = gtk_button_new()!
        gtk_button_set_child(terminal_gtk_button(header), content)
        Widgets.addClasses(header, [CSSClass.flat, InfoStyle.sectionHeader])
        gtk_widget_set_focus_on_click(header, 0)
        Ownership.attach(self, to: header)
        GObjectSignal.connect(header, "clicked") { [weak self] in self?.isCollapsed.toggle() }
    }

    /// The title, and the count pill — none for the directory sections,
    /// which macOS gives a count of zero and so no pill.
    func set(title: String, count: Int?, help: String? = nil) {
        guard title != self.title || count != self.count else { return }
        self.title = title
        self.count = count
        gtk_widget_set_tooltip_text(header, help)
        render()
    }

    /// Shows the section, or hides header and body together.
    func setVisible(_ isVisible: Bool) {
        gtk_widget_set_visible(header, isVisible ? 1 : 0)
        gtk_widget_set_visible(body, isVisible && !isCollapsed ? 1 : 0)
    }

    private func render() {
        gtk_label_set_text(terminal_gtk_label(titleLabel), title)
        gtk_label_set_text(terminal_gtk_label(countLabel), count.map(String.init) ?? "")
        gtk_widget_set_visible(countLabel, (count ?? 0) > 0 ? 1 : 0)
        gtk_image_set_from_icon_name(terminal_gtk_image(chevron), isCollapsed ? "pan-end-symbolic" : "pan-down-symbolic")
        if gtk_widget_get_visible(header) != 0 { gtk_widget_set_visible(body, isCollapsed ? 0 : 1) }
        Widgets.setAccessibleLabel(header, count.map { InfoText.sectionLabel(title, count: $0) } ?? title)
        Widgets.setAccessibleDescription(header, isCollapsed ? InfoText.collapsed : InfoText.expanded)
    }
}

/// A directory with its buttons: the path, then Reveal in File Manager,
/// Open in VS Code when it is installed, and Copy — macOS's
/// `directoryGroup`, which shows Finder, VS Code and Copy.
///
/// Ownership: `widget` owns this object; closures capture it weakly.
final class InfoDirectoryGroup {
    let widget: UnsafeMutablePointer<GtkWidget>
    let pathLabel: UnsafeMutablePointer<GtkWidget>
    let revealButton: UnsafeMutablePointer<GtkWidget>
    let editorButton: UnsafeMutablePointer<GtkWidget>
    let copyButton: UnsafeMutablePointer<GtkWidget>
    private(set) var path = ""
    weak var panel: InfoPanel?

    /// `path` as a file on this machine. Info's directories always are: the
    /// shell's own directory and the project directory as resolved here
    /// (`InfoPanel.directories`), even while the terminal is inside ssh.
    private var directory: LocalFile { LocalFile(path: path) }

    init() {
        pathLabel = Widgets.label("", classes: [InfoStyle.path], wraps: true)
        // Two lines with the head cut, as macOS's `.lineLimit(2)` and
        // `.truncationMode(.head)`: the tail says where you are.
        let label = terminal_gtk_label(pathLabel)
        gtk_label_set_wrap_mode(label, PANGO_WRAP_CHAR)
        gtk_label_set_lines(label, 2)
        gtk_label_set_ellipsize(label, PANGO_ELLIPSIZE_START)
        revealButton = Self.button(icon: "folder-open-symbolic", label: InfoText.reveal, tooltip: InfoText.revealInFileManager)
        editorButton = Self.button(
            icon: "text-x-generic-symbolic", label: InfoPanel.editorName, tooltip: InfoText.openIn(InfoPanel.editorName)
        )
        copyButton = Self.button(icon: "edit-copy-symbolic", label: InfoText.copy, tooltip: InfoText.copyPath)
        let actions = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 4, [revealButton, editorButton, copyButton],
                                  classes: [InfoStyle.directoryActions])
        gtk_box_set_homogeneous(terminal_gtk_box(actions), 1)
        widget = Widgets.box(GTK_ORIENTATION_VERTICAL, [pathLabel, actions])
        Ownership.attach(self, to: widget)

        GObjectSignal.connect(revealButton, "clicked") { [weak self] in
            guard let self else { return }
            self.panel?.reveal(self.directory)
        }
        GObjectSignal.connect(editorButton, "clicked") { [weak self] in
            guard let self else { return }
            self.panel?.openInEditor(self.directory)
        }
        GObjectSignal.connect(copyButton, "clicked") { [weak self] in
            guard let self else { return }
            self.panel?.copyText(self.path)
        }
        // The path's own menu: Copy Path, as on macOS.
        let menuClick = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(menuClick)), guint(GDK_BUTTON_SECONDARY))
        GObjectSignal.onPress(UnsafeMutableRawPointer(menuClick), "released") { [weak self] _, x, y in
            guard let self, !self.path.isEmpty else { return }
            self.panel?.showMenu(for: .directory(self.path), at: (x, y), in: self.pathLabel)
        }
        gtk_widget_add_controller(pathLabel, menuClick)
    }

    func update(path: String, canReveal: Bool, hasEditor: Bool) {
        if path != self.path {
            self.path = path
            // A directory name is the file system's choice: drawn literally.
            let shown = UntrustedText.singleLine(path)
            gtk_label_set_text(terminal_gtk_label(pathLabel), shown)
            gtk_widget_set_tooltip_text(pathLabel, shown)
        }
        gtk_widget_set_visible(revealButton, canReveal ? 1 : 0)
        gtk_widget_set_visible(editorButton, hasEditor ? 1 : 0)
    }

    private static func button(icon: String, label: String, tooltip: String) -> UnsafeMutablePointer<GtkWidget> {
        let image = gtk_image_new_from_icon_name(icon)!
        let text = Widgets.label(label, xalign: 0.5)
        let content = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 4, [image, text])
        gtk_widget_set_halign(content, GTK_ALIGN_CENTER)
        let button = gtk_button_new()!
        gtk_button_set_child(terminal_gtk_button(button), content)
        Widgets.addClasses(button, [CSSClass.flat, InfoStyle.directoryButton])
        gtk_widget_set_tooltip_text(button, tooltip)
        Widgets.setAccessibleLabel(button, tooltip)
        gtk_widget_set_hexpand(button, 1)
        return button
    }
}

/// One process: the green dot, its name, its PID, then CPU and memory —
/// which give way to a Terminate button while the pointer or the keyboard
/// focus is on the row, as macOS swaps them on hover, so the button costs
/// the name no width the rest of the time.
///
/// Ownership: `row` owns this object; closures capture it weakly.
final class InfoProcessRow {
    let row: UnsafeMutablePointer<GtkWidget>
    let content: UnsafeMutablePointer<GtkWidget>
    let nameLabel: UnsafeMutablePointer<GtkWidget>
    let pidLabel: UnsafeMutablePointer<GtkWidget>
    let usageLabel: UnsafeMutablePointer<GtkWidget>
    let terminateButton: UnsafeMutablePointer<GtkWidget>
    private(set) var process: InfoProcess
    weak var panel: InfoPanel?
    private var isHovered = false
    private var hasFocus = false

    init(_ process: InfoProcess, panel: InfoPanel) {
        self.process = process
        self.panel = panel
        let dot = Widgets.box(GTK_ORIENTATION_HORIZONTAL, classes: [InfoStyle.dot])
        gtk_widget_set_valign(dot, GTK_ALIGN_CENTER)
        nameLabel = Widgets.label("", classes: [InfoStyle.name])
        pidLabel = Widgets.label("", classes: [InfoStyle.pid, CSSClass.numeric])
        gtk_label_set_ellipsize(terminal_gtk_label(pidLabel), PANGO_ELLIPSIZE_NONE)
        let spacer = Widgets.box(GTK_ORIENTATION_HORIZONTAL)
        gtk_widget_set_hexpand(spacer, 1)
        usageLabel = Widgets.label("", classes: [InfoStyle.usage, CSSClass.numeric])
        gtk_label_set_ellipsize(terminal_gtk_label(usageLabel), PANGO_ELLIPSIZE_NONE)
        terminateButton = Widgets.button(
            icon: "window-close-symbolic", tooltip: InfoText.terminateProcess,
            accessibleLabel: InfoText.terminateProcess, classes: [CSSClass.flat, InfoStyle.rowAction]
        ) {}
        gtk_widget_set_valign(terminateButton, GTK_ALIGN_CENTER)
        gtk_widget_set_visible(terminateButton, 0)
        content = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 7,
                              [dot, nameLabel, pidLabel, spacer, usageLabel, terminateButton], classes: [InfoStyle.row])
        row = gtk_list_box_row_new()!
        gtk_list_box_row_set_child(terminal_gtk_list_box_row(row), content)
        gtk_list_box_row_set_activatable(terminal_gtk_list_box_row(row), 0)
        Ownership.attach(self, to: row)
        connectSignals()
        update(process)
    }

    func update(_ process: InfoProcess) {
        self.process = process
        let name = UntrustedText.singleLine(process.name)
        gtk_label_set_text(terminal_gtk_label(nameLabel), name)
        gtk_label_set_text(terminal_gtk_label(pidLabel), String(process.pid))
        let usage = InfoText.usage(cpu: String(Int(process.cpu.rounded())), memory: process.memoryLabel)
        gtk_label_set_text(terminal_gtk_label(usageLabel), usage)
        // The executable, then the command line, as the process gave it.
        let details = [process.executable, process.arguments.joined(separator: " ")].filter { !$0.isEmpty }
        gtk_widget_set_tooltip_text(nameLabel, details.isEmpty ? nil : details.map(UntrustedText.singleLine).joined(separator: "\n"))
        Widgets.setAccessibleLabel(row, "\(name) \(process.pid) \(usage)")
        gtk_widget_set_sensitive(terminateButton, panel?.canSignal(process) == true ? 1 : 0)
    }

    /// The button in place of the figures while the row is pointed at or
    /// holds the focus.
    private func showButton() {
        let showsButton = isHovered || hasFocus
        gtk_widget_set_visible(terminateButton, showsButton ? 1 : 0)
        gtk_widget_set_visible(usageLabel, showsButton ? 0 : 1)
    }

    private func connectSignals() {
        GObjectSignal.connect(terminateButton, "clicked") { [weak self] in
            guard let self else { return }
            self.panel?.signal(self.process, force: false)
        }
        let motion = gtk_event_controller_motion_new()!
        GObjectSignal.onPoint(UnsafeMutableRawPointer(motion), "enter") { [weak self] _, _ in
            self?.isHovered = true
            self?.showButton()
        }
        GObjectSignal.connect(UnsafeMutableRawPointer(motion), "leave") { [weak self] in
            self?.isHovered = false
            self?.showButton()
        }
        gtk_widget_add_controller(row, motion)
        let focus = gtk_event_controller_focus_new()!
        GObjectSignal.connect(UnsafeMutableRawPointer(focus), "enter") { [weak self] in
            self?.hasFocus = true
            self?.showButton()
        }
        GObjectSignal.connect(UnsafeMutableRawPointer(focus), "leave") { [weak self] in
            self?.hasFocus = false
            self?.showButton()
        }
        gtk_widget_add_controller(row, focus)
        InfoMenus.attach(to: content, keysOn: row) { [weak self] point in
            guard let self, let panel = self.panel else { return }
            panel.showMenu(for: .process(self.process), at: point ?? (24, Double(gtk_widget_get_height(self.content))), in: self.content)
        }
    }
}

/// One listening port: the network icon, the port, the process, and an
/// arrow while the pointer is on the row. Activating it — a click, Return —
/// opens it in the browser, as macOS's row is a button.
///
/// Ownership: `row` owns this object; closures capture it weakly.
final class InfoPortRow {
    let row: UnsafeMutablePointer<GtkWidget>
    let content: UnsafeMutablePointer<GtkWidget>
    let portLabel: UnsafeMutablePointer<GtkWidget>
    let nameLabel: UnsafeMutablePointer<GtkWidget>
    private(set) var port: InfoPort
    weak var panel: InfoPanel?

    init(_ port: InfoPort, panel: InfoPanel) {
        self.port = port
        self.panel = panel
        let icon = gtk_image_new_from_icon_name("network-wired-symbolic")!
        Widgets.addClasses(icon, [InfoStyle.portIcon])
        portLabel = Widgets.label("", classes: [InfoStyle.port, CSSClass.numeric])
        gtk_label_set_ellipsize(terminal_gtk_label(portLabel), PANGO_ELLIPSIZE_NONE)
        nameLabel = Widgets.label("", classes: [InfoStyle.pid])
        gtk_widget_set_hexpand(nameLabel, 1)
        let arrow = gtk_image_new_from_icon_name("go-next-symbolic")!
        Widgets.addClasses(arrow, [InfoStyle.rowAction])
        content = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 7, [icon, portLabel, nameLabel, arrow], classes: [InfoStyle.row])
        row = gtk_list_box_row_new()!
        gtk_list_box_row_set_child(terminal_gtk_list_box_row(row), content)
        Ownership.attach(self, to: row)
        InfoMenus.attach(to: content, keysOn: row) { [weak self] point in
            guard let self, let panel = self.panel else { return }
            panel.showMenu(for: .port(self.port), at: point ?? (24, Double(gtk_widget_get_height(self.content))), in: self.content)
        }
        update(port)
    }

    func update(_ port: InfoPort) {
        self.port = port
        gtk_label_set_text(terminal_gtk_label(portLabel), String(port.port))
        let name = UntrustedText.singleLine(port.processName)
        gtk_label_set_text(terminal_gtk_label(nameLabel), name)
        gtk_widget_set_tooltip_text(row, InfoText.open(port.urlString))
        Widgets.setAccessibleLabel(row, "\(port.port) \(name)")
    }
}

/// The secondary click and the menu keys (Menu, Shift+F10) of a row.
enum InfoMenus {
    /// `show` gets the click's point in `anchor`, or nil from the keyboard.
    static func attach(
        to anchor: UnsafeMutablePointer<GtkWidget>, keysOn focusable: UnsafeMutablePointer<GtkWidget>,
        show: @escaping @MainActor ((x: Double, y: Double)?) -> Void
    ) {
        // Claimed on the press, opened on the release, as the file tree's
        // rows do: the popover never receives a release for a press it did
        // not see.
        let click = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(click)), guint(GDK_BUTTON_SECONDARY))
        GObjectSignal.onPress(UnsafeMutableRawPointer(click), "pressed") { _, _, _ in
            gtk_gesture_set_state(terminal_gtk_gesture(UnsafeMutableRawPointer(click)), GTK_EVENT_SEQUENCE_CLAIMED)
        }
        GObjectSignal.onPress(UnsafeMutableRawPointer(click), "released") { _, x, y in show((x, y)) }
        gtk_widget_add_controller(anchor, click)

        let keys = gtk_event_controller_key_new()!
        GObjectSignal.onKeyPressed(keys) { keyval, _, state in
            let shift = state.rawValue & GDK_SHIFT_MASK.rawValue != 0
            guard Int32(keyval) == GDK_KEY_Menu || (shift && Int32(keyval) == GDK_KEY_F10) else { return false }
            show(nil)
            return true
        }
        gtk_widget_add_controller(focusable, keys)
    }
}
