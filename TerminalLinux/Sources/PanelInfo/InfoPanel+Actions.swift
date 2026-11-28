//
//  InfoPanel+Actions.swift
//  TerminalLinux
//
//  The row menus of terminal/RightSidebarView.swift (`InfoProcessRow` and
//  `InfoPortRow`'s `contextMenu`, `directoryGroup`'s Copy Path) at c8401e4.
//

import CGtk
import Foundation
import GtkInterop
import ShellPanels
import TerminalCore

extension InfoPanel {
    /// The menus' actions, on the panel's own group. Each acts on the menu's
    /// target and is disabled without one of its kind, which greys the item.
    func makeActions() -> [ActionCommand] {
        func command(
            _ name: String, isEnabled: @escaping @MainActor (InfoPanel, InfoTarget) -> Bool,
            run: @escaping @MainActor (InfoPanel, InfoTarget) -> Void
        ) -> ActionCommand {
            ActionCommand(
                name: name,
                isEnabled: { [weak self] in
                    guard let self, let target = self.menuTarget else { return false }
                    return isEnabled(self, target)
                },
                run: { [weak self] in
                    guard let self, let target = self.menuTarget else { return }
                    run(self, target)
                }
            )
        }
        func process(_ target: InfoTarget) -> InfoProcess? {
            if case .process(let process) = target { return process }
            return nil
        }
        func port(_ target: InfoTarget) -> InfoPort? {
            if case .port(let port) = target { return port }
            return nil
        }
        return [
            command("terminate", isEnabled: { panel, target in process(target).map(panel.canSignal) ?? false }) { panel, target in
                if let process = process(target) { panel.signal(process, force: false) }
            },
            command("force-kill", isEnabled: { panel, target in process(target).map(panel.canSignal) ?? false }) { panel, target in
                if let process = process(target) { panel.signal(process, force: true) }
            },
            command("copy-pid", isEnabled: { _, target in process(target) != nil }) { panel, target in
                if let process = process(target) { panel.copyText(String(process.pid)) }
            },
            command("copy-executable", isEnabled: { _, target in process(target).map { !$0.executable.isEmpty } ?? false }) { panel, target in
                if let process = process(target) { panel.copyText(process.executable) }
            },
            command("open-port", isEnabled: { panel, target in port(target) != nil && panel.openURL != nil }) { panel, target in
                if let port = port(target) { panel.open(port) }
            },
            command("copy-url", isEnabled: { _, target in port(target) != nil }) { panel, target in
                if let port = port(target) { panel.copyText(port.urlString) }
            },
            command("kill-port", isEnabled: { panel, target in port(target).map(panel.canSignal) ?? false }) { panel, target in
                if let port = port(target) { panel.kill(port) }
            },
            command("copy-path", isEnabled: { _, target in
                if case .directory = target { return true }
                return false
            }) { panel, target in
                if case .directory(let path) = target { panel.copyText(path) }
            },
        ]
    }

    /// The menu for `target`, as macOS builds each row's.
    func menuItems(for target: InfoTarget) -> [MenuItem] {
        func item(_ label: String, _ name: String) -> MenuItem {
            .action(label, "\(Self.actionPrefix).\(name)")
        }
        switch target {
        case .process:
            return [
                .section([item(InfoText.terminate, "terminate"), item(InfoText.forceKill, "force-kill")]),
                .section([item(InfoText.copyPID, "copy-pid"), item(InfoText.copyExecutablePath, "copy-executable")]),
            ]
        case .port(let port):
            return [
                .section([item(InfoText.openInBrowser, "open-port"), item(InfoText.copyURL, "copy-url")]),
                .section([item(InfoText.killProcess(UntrustedText.singleLine(port.processName)), "kill-port")]),
            ]
        case .directory:
            return [item(InfoText.copyPath, "copy-path")]
        }
    }

    /// Opens the menu for `target` at `point` in `anchor`; the actions act on
    /// `target` until it closes.
    @discardableResult
    func showMenu(
        for target: InfoTarget, at point: (x: Double, y: Double), in anchor: UnsafeMutablePointer<GtkWidget>
    ) -> UnsafeMutablePointer<GtkWidget>? {
        let serial = prepareMenu(for: target)
        guard gtk_widget_get_mapped(anchor) != 0 else {
            endMenu(serial)
            return nil
        }
        let menu = Menus.make(menuItems(for: target))
        defer { g_object_unref(UnsafeMutableRawPointer(menu)) }
        let popover = Menus.popover(menu, at: point, in: anchor)
        GObjectSignal.connect(popover, "closed") { [weak self] in
            // After the chosen item has run: GTK closes the menu first and
            // activates the item next, in the same turn.
            GLibTimeout.once(after: 0) { [weak self] in self?.endMenu(serial) }
        }
        return popover
    }

    /// Points the actions at `target` and refreshes their enabled states.
    /// Returns the menu's number for `endMenu`.
    @discardableResult
    func prepareMenu(for target: InfoTarget) -> Int {
        menuSerial += 1
        menuTarget = target
        actions.refresh()
        return menuSerial
    }

    /// Drops the target of menu `serial`, unless a later menu took over.
    func endMenu(_ serial: Int) {
        guard serial == menuSerial else { return }
        menuTarget = nil
        actions.refresh()
    }
}
