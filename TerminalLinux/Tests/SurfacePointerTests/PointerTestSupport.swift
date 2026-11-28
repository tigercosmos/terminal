//
//  PointerTestSupport.swift
//  TerminalLinux
//

import Foundation
import SurfacePointer
import TerminalSurface

/// An 80×24 grid of 8×16 cells at scale 2 inside the default padding.
let standardMetrics = CellMetrics(cellWidth: 8, cellHeight: 16, baseline: 12, scale: 2)
let standardGeometry = PaneGeometry(
    viewSize: CGSize(width: 20 + 80 * 8, height: 16 + 24 * 16), metrics: standardMetrics
)

/// A point inside a viewport cell, on its left or right half, with no sub-row
/// shift in play.
func point(line: Int, column: Int, rightHalf: Bool = false) -> CGPoint {
    CGPoint(
        x: 10 + CGFloat(column) * 8 + (rightHalf ? 6 : 2),
        y: 8 + CGFloat(line) * 16 + 8
    )
}

func cell(_ line: Int, _ column: Int, right: Bool = false) -> PointerCell {
    PointerCell(line: line, column: column, rightHalf: right)
}

/// `CSI` + text as bytes, for SGR reports.
func csi(_ text: String) -> [UInt8] {
    [0x1b, 0x5b] + Array(text.utf8)
}

/// Stands in for the bridge: applies the controller's actions the way the GTK
/// layer would carry them out against `terminal_alacritty_*`, so a test can
/// check where a gesture leaves the emulator, not only what was asked of it.
struct FakeTerminal {
    struct Selection: Equatable {
        var anchor: PointerCell
        var end: PointerCell
        var kind: SelectionKind
    }

    var controller = PointerController()
    var mode: PointerTerminalMode = []
    var geometry = standardGeometry
    var displayOffset = 0
    var scrollbackLines = 0
    var links: [PointerLink] = []

    var selection: Selection?
    var written: [UInt8] = []
    var primaryPublishes = 0
    var primaryPastes = 0
    var cursorKeys: [(up: Bool, count: Int)] = []
    var linkLookups = 0

    var context: PointerContext {
        PointerContext(
            mode: mode, geometry: geometry,
            displayOffset: displayOffset, scrollbackLines: scrollbackLines
        )
    }

    @discardableResult
    mutating func send(_ event: PointerEvent) -> [PointerAction] {
        let links = links
        var lookups = 0
        let actions = controller.handle(event, in: context) { cell in
            lookups += 1
            return links.first { link in
                link.startLine == cell.line && link.endLine == cell.line
                    && (link.startColumn...link.endColumn).contains(cell.column)
            }
        }
        linkLookups += lookups
        apply(actions)
        return actions
    }

    mutating func revalidate() -> [PointerAction] {
        let links = links
        let actions = controller.revalidateHover(in: context) { cell in
            links.first { $0.startLine == cell.line && ($0.startColumn...$0.endColumn).contains(cell.column) }
        }
        apply(actions)
        return actions
    }

    mutating func apply(_ actions: [PointerAction]) {
        for action in actions {
            switch action {
            case .writeControl(let bytes):
                written += bytes
            case let .startSelection(cell, kind):
                selection = Selection(anchor: cell, end: cell, kind: kind)
            case let .extendSelection(cell, fallback):
                if selection != nil {
                    selection?.end = cell
                } else {
                    selection = Selection(anchor: cell, end: cell, kind: fallback)
                }
            case .updateSelection(let cell):
                selection?.end = cell
            case .publishPrimarySelection:
                primaryPublishes += 1
            case .pastePrimarySelection:
                primaryPastes += 1
            case .scrollViewport(let lines):
                // The emulator's own clamp, so a test catches an unclamped ask.
                displayOffset = min(max(displayOffset + lines, 0), scrollbackLines)
            case let .sendCursorKeys(up, count):
                cursorKeys.append((up, count))
            default:
                break
            }
        }
    }

    mutating func scroll(_ scroll: PointerScroll, modifiers: PointerModifiers = []) {
        send(.scrolled(scroll, modifiers: modifiers))
    }
}
