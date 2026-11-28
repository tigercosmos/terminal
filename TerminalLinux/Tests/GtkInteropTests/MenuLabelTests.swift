//
//  MenuLabelTests.swift
//  TerminalLinux
//

import CGtk
import Foundation
import Testing

@testable import GtkInterop

/// `Menus.label`, which `Menus.make` and `Dialogs` apply to every label they
/// hand GTK, and a scan of the whole Linux app for labels handed to GTK
/// some other way.
struct MenuLabelTests {
    @Test func underscoresAreDoubledAndNothingElseChanges() {
        #expect(Menus.label("my_app") == "my__app")
        #expect(Menus.label("_a__b_") == "__a____b__")
        #expect(Menus.label("Kill Process (node)") == "Kill Process (node)")
        #expect(Menus.label("") == "")
    }

    // MARK: - The scan

    /// Every label handed straight to something that reads `_` as a
    /// mnemonic — a raw `GMenu` call, WebKit's context menu, a dialog's own
    /// button — rather than through `Menus.make` or `Dialogs`, is the app's
    /// own localized constant, goes through `Menus.label`, or is one of the
    /// reviewed expressions below, each built only from the app's own text.
    /// A label built from a name, by interpolation or through a `…Text`
    /// function taking one, fails here until it is wrapped.
    @Test func everyRawLabelBuiltFromANameGoesThroughTheHelper() throws {
        let sites = try MenuLabelScan.sites(under: MenuLabelScan.sourcesDirectory)
        // The scan finds what it is meant to: the helpers' own calls, the
        // clipboard prompts' buttons and the browser's link menu among them.
        #expect(sites.count > 8, "only \(sites.count) labels found")
        #expect(sites.contains { $0.file.hasSuffix("GtkInterop/Menus.swift") && $0.expression == "Menus.label(text)" })
        #expect(sites.contains { $0.file.hasSuffix("PaneClipboardGtk/PaneClipboardPrompt.swift") })
        #expect(sites.contains { $0.file.hasSuffix("ShellBrowser/BrowserSurface.swift") })
        let unsafe = sites.filter { !MenuLabelScan.isSafe($0) }
        #expect(unsafe.isEmpty, "labels GTK reads mnemonics in, built from text the app did not write — wrap them in Menus.label, or build them with Menus.make or Dialogs: \(unsafe.map { "\($0.file):\($0.line): \($0.expression)" })")
    }

    /// The scan itself: it flags what it must and passes what it may.
    @Test func theScanTellsALabelFromAName() {
        func check(_ source: String) -> [String] {
            MenuLabelScan.sites(in: source, file: "Sources/Piece/Example.swift").filter { !MenuLabelScan.isSafe($0) }.map(\.expression)
        }
        #expect(check(#"g_menu_append(section, InfoText.copyPath, "info.copy-path")"#).isEmpty)
        #expect(check(#"g_menu_append(section, Menus.label(InfoText.killProcess(name)), "info.kill")"#).isEmpty)
        #expect(check(#"g_menu_append(section, InfoText.killProcess(name), "info.kill")"#) == ["InfoText.killProcess(name)"])
        #expect(check(#"g_menu_append(section, branch, "git.switch")"#) == ["branch"])
        #expect(check(#"let item = g_menu_item_new(GitText.singleLine(remote), nil)"#) == ["GitText.singleLine(remote)"])
        #expect(check(#"gtk_dialog_add_button(dialog, "Open \(link)", 1)"#) == [#""Open \(link)""#])
        // What `Menus.make` and `Dialogs` escape themselves is not a site,
        // and neither is a call on a value or a declaration.
        #expect(check(#".action("Kill \(name)", "info.kill")"#).isEmpty)
        #expect(check(#"DialogButton(confirmation.title, role: .destructive)"#).isEmpty)
        #expect(check("menu.g_menu_append(x, name, y)\nfunc g_menu_item_new(_ label: String) {}").isEmpty)
        // Parentheses inside a string or an interpolation do not end the argument.
        #expect(check(#"g_menu_append(section, "a (\(f("x)")))", "y")"#) == [#""a (\(f("x)")))""#])
    }
}

/// Finds the labels in Swift source handed straight to something that reads
/// mnemonics in them.
enum MenuLabelScan {
    struct Site {
        var file: String
        var line: Int
        var expression: String
    }

    static let sourcesDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources")

    /// The calls whose argument at that index is a label read for
    /// mnemonics: GTK's, GLib's and WebKit's own. `MenuItem`s and
    /// `DialogButton`s are not among them: `Menus.make` and `Dialogs` escape
    /// those, through these same calls.
    static let calls: [(name: String, index: Int)] = [
        ("g_menu_append(", 1), ("g_menu_prepend(", 1), ("g_menu_insert(", 2),
        ("g_menu_item_new(", 0), ("g_menu_item_set_label(", 1), ("g_menu_append_submenu(", 1),
        ("webkit_context_menu_item_new_from_gaction(", 1), ("webkit_context_menu_item_new_from_stock_action_with_label(", 1),
        ("gtk_dialog_add_button(", 1), ("gtk_button_new_with_mnemonic(", 0), ("gtk_label_new_with_mnemonic(", 0),
        ("gtk_check_button_new_with_mnemonic(", 0), ("gtk_toggle_button_new_with_mnemonic(", 0),
    ]

    /// Labels built from the app's own text that are not a bare constant,
    /// by file.
    static let reviewed: [String: Set<String>] = [
        // The clipboard prompts' buttons, `PaneClipboardText` cases.
        "PaneClipboardGtk/PaneClipboardPrompt.swift": ["prompt.refuseLabel.localized", "prompt.approveLabel.localized"],
        // The link menu's three entries, `BrowserText` constants in a list.
        "ShellBrowser/BrowserSurface.swift": ["label"],
    ]

    static func isSafe(_ site: Site) -> Bool {
        let expression = site.expression
        if expression.hasPrefix("Menus.label(") || expression == "nil" { return true }
        // A localized constant: `InfoText.copyPath`.
        if expression.range(of: #"^[A-Z][A-Za-z]*Text\.[a-zA-Z]+$"#, options: .regularExpression) != nil { return true }
        return reviewed.contains { site.file.hasSuffix($0.key) && $0.value.contains(expression) }
    }

    static func sites(under directory: URL) throws -> [Site] {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        return try files.flatMap { url in
            let relative = String(url.path.dropFirst(directory.path.count + 1))
            return sites(in: try String(contentsOf: url, encoding: .utf8), file: relative)
        }
    }

    /// The label arguments in `source`, each with its line.
    static func sites(in source: String, file: String) -> [Site] {
        let text = Array(stripComments(source))
        var found: [Site] = []
        for (name, index) in calls {
            for start in occurrences(of: Array(name), in: text) where isCallStart(text, at: start, name: name) {
                let arguments = splitArguments(text, from: start + name.count)
                guard arguments.indices.contains(index) else { continue }
                let line = text[..<start].filter { $0 == "\n" }.count + 1
                found.append(Site(file: file, line: line, expression: arguments[index].trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
        return found
    }

    private static func occurrences(of pattern: [Character], in text: [Character]) -> [Int] {
        guard text.count >= pattern.count else { return [] }
        return (0...(text.count - pattern.count)).filter { start in
            text[start] == pattern[0] && Array(text[start..<start + pattern.count]) == pattern
        }
    }

    /// Whether `name` at `index` is a call of that function rather than
    /// part of another name, a member call on a value or a declaration
    /// (`func g_menu_item_new(`).
    private static func isCallStart(_ text: [Character], at index: Int, name: String) -> Bool {
        let previous = index > 0 ? text[index - 1] : " "
        let isNamePart = previous.isLetter || previous.isNumber || previous == "_"
        guard !isNamePart, previous != "." else { return false }
        return !String(text[max(0, index - 5)..<index]).hasSuffix("func ")
    }

    /// The top-level arguments of the call whose `(` ends just before
    /// `from`, as written, up to its `)`; string literals and their
    /// interpolations are kept whole.
    private static func splitArguments(_ text: [Character], from: Int) -> [String] {
        enum Context {
            case string
            /// An interpolation, opened at this bracket depth.
            case interpolation(Int)
        }
        var contexts: [Context] = []
        var arguments: [String] = []
        var current = ""
        var depth = 0
        var index = from
        while index < text.count {
            let character = text[index]
            index += 1
            if case .string? = contexts.last {
                current.append(character)
                if character == "\\", index < text.count {
                    let next = text[index]
                    current.append(next)
                    index += 1
                    if next == "(" {
                        depth += 1
                        contexts.append(.interpolation(depth))
                    }
                } else if character == "\"" {
                    contexts.removeLast()
                }
                continue
            }
            switch character {
            case "\"":
                contexts.append(.string)
                current.append(character)
            case "(", "[", "{":
                depth += 1
                current.append(character)
            case ")", "]", "}":
                if case .interpolation(let opened)? = contexts.last, opened == depth {
                    contexts.removeLast()
                    depth -= 1
                    current.append(character)
                } else if depth == 0 {
                    arguments.append(current)
                    return arguments
                } else {
                    depth -= 1
                    current.append(character)
                }
            case "," where depth == 0:
                arguments.append(current)
                current = ""
            default:
                current.append(character)
            }
        }
        arguments.append(current)
        return arguments
    }

    /// `source` with `//` comments blanked out, so a label named in a
    /// comment is not taken for one in code. Strings are left alone.
    private static func stripComments(_ source: String) -> String {
        source.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
            let trimmed = line.drop { $0 == " " }
            return trimmed.hasPrefix("//") ? "" : line
        }.joined(separator: "\n")
    }
}
