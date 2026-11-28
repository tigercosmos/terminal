//
//  ThemeBrowser.swift
//  TerminalLinux
//
//  Ported from terminal/TerminalCommandLine.swift (`ThemeBrowser`) at
//  c8401e4, with the terminal driven through termios instead of ncurses.
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import TerminalResources

/// The theme catalog as `theme.list` answers it — the `themes.json` macOS
/// writes.
struct ThemeState {
    struct Theme: Equatable {
        let name: String
        let appearance: ThemeAppearance
        let background: String
        let foreground: String
    }

    let appearance: ThemeAppearance
    let selectedDark: String
    let selectedLight: String
    let themes: [Theme]

    init(_ value: KeroJSONValue) throws {
        let object = value.objectValue ?? [:]
        guard object["version"]?.intValue == 1 else {
            let version = object["version"]?.intValue ?? 0
            throw CLIError.message(
                AppLocalization.string("This terminal CLI does not understand theme catalog version \(version).")
            )
        }
        appearance = object["appearance"]?.stringValue.flatMap(ThemeAppearance.init(rawValue:)) ?? .dark
        selectedDark = object["selectedDark"]?.stringValue ?? ""
        selectedLight = object["selectedLight"]?.stringValue ?? ""
        themes = (object["themes"]?.arrayValue ?? []).compactMap { value in
            guard let theme = value.objectValue, let name = theme["name"]?.stringValue,
                  let appearance = theme["appearance"]?.stringValue.flatMap(ThemeAppearance.init(rawValue:))
            else { return nil }
            return Theme(
                name: name, appearance: appearance, background: theme["background"]?.stringValue ?? "",
                foreground: theme["foreground"]?.stringValue ?? ""
            )
        }
    }
}

enum ThemeAppearance: String {
    case dark
    case light

    var title: String {
        switch self {
        case .dark: return AppLocalization.string("Dark")
        case .light: return AppLocalization.string("Light")
        }
    }

    var other: ThemeAppearance {
        switch self {
        case .dark: return .light
        case .light: return .dark
        }
    }
}

/// `terminal +themes`: a filtered list of the app's themes, each previewed
/// across the running app as the selection moves onto it. Return saves the
/// selection; Esc, Ctrl+C, Ctrl+D and Ctrl+Q restore the theme that was
/// showing before.
///
/// The keys, the layout and the requests are macOS's. macOS drives the
/// terminal with ncurses for its key decoding and alternate screen; this
/// does both itself — raw mode through termios, the alternate screen and
/// cursor with escape sequences, the few keys the list needs decoded by
/// `ThemeBrowserKeys` — so the command needs no curses library to build.
///
/// A preview is never left behind: the app restores the saved theme when
/// this invocation cancels, and also on its own once this process is gone
/// (`AutomationThemePreviews`). A hangup — the pane closing — or a
/// termination signal ends the loop like a cancel, so the terminal is put
/// back and the cancel is sent at once; a SIGKILL leaves that to the app.
final class ThemeBrowser {
    private let connection: AppConnection
    private let state: ThemeState
    private let invocationID = UUID().uuidString
    private var appearance: ThemeAppearance
    private var selectedNames: [ThemeAppearance: String]
    private var query = ""
    private var didPreview = false
    private var didSave = false
    private var terminal: RawTerminal?

    init(connection: AppConnection, state: ThemeState, initialAppearance: ThemeAppearance?) {
        self.connection = connection
        self.state = state
        appearance = initialAppearance ?? state.appearance
        selectedNames = [.dark: state.selectedDark, .light: state.selectedLight]
    }

    /// The saved theme and its appearance; nil when cancelled. A signal that
    /// ended the loop is re-raised once the terminal is restored.
    func run() throws -> (theme: String, appearance: ThemeAppearance)? {
        guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
            throw CLIError.message(
                AppLocalization.string("`terminal +themes` needs an interactive terminal. Use `terminal +themes --list` to print theme names.")
            )
        }
        guard !themes(for: appearance).isEmpty else {
            throw CLIError.message(AppLocalization.string("Terminal did not provide any \(appearance.title) themes."))
        }

        let terminal = try RawTerminal()
        self.terminal = terminal
        defer {
            terminal.restore()
            if didPreview && !didSave {
                try? connection.themeRequest(method: "theme.cancel", params: ["id": .string(invocationID)])
            }
        }

        normalizeSelection()
        try previewSelection()
        draw()

        while true {
            switch terminal.readKey() {
            case .up:
                try moveSelection(by: -1)
            case .down:
                try moveSelection(by: 1)
            case .pageUp:
                try moveSelection(by: -max(1, listHeight() - 1))
            case .pageDown:
                try moveSelection(by: max(1, listHeight() - 1))
            case .tab:
                appearance = appearance.other
                query = ""
                normalizeSelection()
                try previewSelection()
            case .backspace:
                if !query.isEmpty {
                    query.removeLast()
                    normalizeSelection()
                    try previewSelection()
                }
            case .clearQuery:
                if !query.isEmpty {
                    query = ""
                    normalizeSelection()
                    try previewSelection()
                }
            case .character(let character):
                query.append(character)
                normalizeSelection()
                try previewSelection()
            case .enter:
                guard let theme = selectedTheme else { continue }
                // Answered once the app has saved it: no pause is needed for
                // the request to arrive before this process exits.
                try connection.themeRequest(method: "theme.save", params: [
                    "id": .string(invocationID), "appearance": .string(appearance.rawValue),
                    "theme": .string(theme.name),
                ])
                didSave = true
                return (theme.name, appearance)
            case .cancel:
                return nil
            case .resize:
                break
            case .none:
                continue
            }
            draw()
        }
    }

    /// The signal that ended the last `run`, if one did.
    var endingSignal: Int32? { terminal?.endingSignal }

    // MARK: - The list

    private var filteredThemes: [ThemeState.Theme] {
        let candidates = themes(for: appearance)
        guard !query.isEmpty else { return candidates }
        return candidates.filter { Self.fuzzyMatch(query.lowercased(), in: $0.name.lowercased()) }
    }

    private var selectedTheme: ThemeState.Theme? {
        guard let name = selectedNames[appearance] else { return nil }
        return filteredThemes.first { $0.name == name }
    }

    private func themes(for appearance: ThemeAppearance) -> [ThemeState.Theme] {
        state.themes.filter { $0.appearance == appearance }
    }

    private func normalizeSelection() {
        let filtered = filteredThemes
        guard !filtered.isEmpty else { return }
        if selectedTheme == nil {
            selectedNames[appearance] = filtered[0].name
        }
    }

    private func moveSelection(by offset: Int) throws {
        let filtered = filteredThemes
        guard !filtered.isEmpty else { return }
        let current = filtered.firstIndex { $0.name == selectedNames[appearance] } ?? 0
        let next = min(max(current + offset, 0), filtered.count - 1)
        guard filtered[next].name != selectedNames[appearance] else { return }
        selectedNames[appearance] = filtered[next].name
        try previewSelection()
    }

    /// Unlike macOS's notification, the request is answered: a refusal —
    /// the app could not find the process, or no longer offers the theme —
    /// ends the browser with the app's reason rather than showing a
    /// selection the app is not drawing.
    private func previewSelection() throws {
        guard let theme = selectedTheme else { return }
        try connection.themeRequest(
            method: "theme.preview",
            params: Self.previewParameters(id: invocationID, appearance: appearance, theme: theme.name)
        )
        didPreview = true
    }

    /// `theme.preview`'s parameters: the invocation and the choice. No
    /// `pid`, which macOS's notification carries: the app takes the
    /// preview's owner from the socket's other end, and a PID named here
    /// would go unread.
    static func previewParameters(id: String, appearance: ThemeAppearance, theme: String) -> [String: KeroJSONValue] {
        ["id": .string(id), "appearance": .string(appearance.rawValue), "theme": .string(theme)]
    }

    // MARK: - Drawing

    private func draw() {
        let width = RawTerminal.size().columns
        let height = listHeight()
        let filtered = filteredThemes
        let selectedIndex = filtered.firstIndex { $0.name == selectedNames[appearance] }
        let start: Int
        if let selectedIndex {
            start = min(max(0, selectedIndex - height / 2), max(0, filtered.count - height))
        } else {
            start = 0
        }
        let visible = filtered.dropFirst(start).prefix(height)

        var output = "\u{1B}[2J\u{1B}[H"
        output += "  \u{1B}[1mTerminal +themes\u{1B}[0m"
        output += "  \u{1B}[2m"
            + AppLocalization.string("\(appearance.title) palette · Tab switches appearance")
            + "\u{1B}[0m\r\n"
        output += "  \u{1B}[2m" + AppLocalization.string("Type to filter:") + " \u{1B}[0m"
        output += query.isEmpty ? "\u{1B}[2m" + AppLocalization.string("(all themes)") + "\u{1B}[0m" : query
        output += "\r\n\r\n"

        if visible.isEmpty {
            output += "  \u{1B}[2m" + AppLocalization.string("No themes match “\(query)”.") + "\u{1B}[0m\r\n"
        } else {
            for (offset, theme) in visible.enumerated() {
                let index = start + offset
                let selected = index == selectedIndex
                let marker = selected ? "\u{1B}[1m›\u{1B}[0m" : " "
                let swatch = Self.swatch(theme)
                let reserved = 10
                let availableNameWidth = max(8, width - reserved)
                let name = String(theme.name.prefix(availableNameWidth))
                let style = selected ? "\u{1B}[1m" : ""
                output += " \(marker) \(swatch) \(style)\(name)\u{1B}[0m\r\n"
            }
        }

        let padding = max(0, height - max(1, visible.count))
        if padding > 0 {
            output += String(repeating: "\r\n", count: padding)
        }
        output += "\r\n  \u{1B}[2m"
            + AppLocalization.string("↑↓ navigate · Return save · Esc cancel · Tab light/dark")
            + "\u{1B}[0m"
        RawTerminal.write(output)
    }

    private func listHeight() -> Int {
        max(3, RawTerminal.size().rows - 7)
    }

    static func fuzzyMatch(_ query: String, in candidate: String) -> Bool {
        var queryIndex = query.startIndex
        for character in candidate {
            guard queryIndex != query.endIndex else { return true }
            if character == query[queryIndex] {
                query.formIndex(after: &queryIndex)
            }
        }
        return queryIndex == query.endIndex
    }

    private static func swatch(_ theme: ThemeState.Theme) -> String {
        guard let background = rgb(theme.background), let foreground = rgb(theme.foreground) else { return " Aa " }
        return "\u{1B}[48;2;\(background.r);\(background.g);\(background.b)m"
            + "\u{1B}[38;2;\(foreground.r);\(foreground.g);\(foreground.b)m"
            + " Aa \u{1B}[0m"
    }

    private static func rgb(_ hex: String) -> (r: Int, g: Int, b: Int)? {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, let value = Int(digits, radix: 16) else { return nil }
        return ((value >> 16) & 0xff, (value >> 8) & 0xff, value & 0xff)
    }
}

// MARK: - Keys

/// The keys the browser acts on, decoded from what the terminal sends —
/// the codes macOS's `readKey` maps from ncurses, as bytes.
enum ThemeBrowserKey: Equatable {
    case up
    case down
    case pageUp
    case pageDown
    case tab
    case backspace
    case clearQuery
    case character(Character)
    case enter
    case cancel
    /// The window changed size: draw again.
    case resize
    case none
}

enum ThemeBrowserKeys {
    /// The next key at the start of `bytes`, and how many bytes it took;
    /// nil while `bytes` may be the start of an escape sequence still
    /// arriving. With `complete`, nothing more is coming: a lone Esc is a
    /// cancel, as ncurses decides after its escape delay.
    ///
    /// An escape sequence the list has no use for, or an Alt chord, is
    /// `.none` and swallows whatever else arrived with it — ncurses's
    /// `flushinp` on macOS — so its tail never reads as typed text.
    static func next(_ bytes: [UInt8], complete: Bool) -> (key: ThemeBrowserKey, length: Int)? {
        guard let first = bytes.first else { return nil }
        switch first {
        case 0x1B:
            return escape(bytes, complete: complete)
        case 3, 4, 17:
            return (.cancel, 1)
        case 9:
            return (.tab, 1)
        case 10, 13:
            return (.enter, 1)
        case 21:
            return (.clearQuery, 1)
        case 8, 127:
            return (.backspace, 1)
        case 14:
            return (.down, 1)
        case 16:
            return (.up, 1)
        case 32...126:
            return (.character(Character(UnicodeScalar(first))), 1)
        default:
            return (.none, 1)
        }
    }

    private static func escape(_ bytes: [UInt8], complete: Bool) -> (key: ThemeBrowserKey, length: Int)? {
        guard bytes.count > 1 else { return complete ? (.cancel, 1) : nil }
        let introducer = bytes[1]
        guard introducer == UInt8(ascii: "[") || introducer == UInt8(ascii: "O") else {
            return (.none, bytes.count)
        }
        // Parameters and intermediates, then one final byte (ECMA-48).
        var index = 2
        while index < bytes.count, (0x20...0x3F).contains(bytes[index]) { index += 1 }
        guard index < bytes.count else { return complete ? (.none, bytes.count) : nil }
        let final = bytes[index]
        let parameters = String(decoding: bytes[2..<index], as: UTF8.self)
        let key: ThemeBrowserKey = switch (final, parameters) {
        case (UInt8(ascii: "A"), ""): .up
        case (UInt8(ascii: "B"), ""): .down
        case (UInt8(ascii: "~"), "5"): .pageUp
        case (UInt8(ascii: "~"), "6"): .pageDown
        case (UInt8(ascii: "M"), "") where introducer == UInt8(ascii: "O"): .enter
        default: .none
        }
        return key == .none ? (.none, bytes.count) : (key, index + 1)
    }
}

// MARK: - The terminal

/// Standard input in raw mode on the alternate screen, until `restore`.
///
/// Signals reach the loop through a pipe: the handler only writes the
/// signal's number to it, which is all a handler may safely do, and
/// `readKey` returns a cancel for it — or a resize for SIGWINCH — on the
/// main thread, where the terminal is put back and the app told.
final class RawTerminal {
    private var saved = termios()
    private var isRaw = false
    private var pending: [UInt8] = []
    private(set) var endingSignal: Int32?

    /// How long a lone Esc waits for the rest of a sequence — ncurses's
    /// `set_escdelay(25)` on macOS.
    static let escapeDelay: Int32 = 25

    static let handledSignals = [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGWINCH]

    init() throws {
        guard tcgetattr(STDIN_FILENO, &saved) == 0 else {
            throw CLIError.message(AppLocalization.string("Could not initialize the interactive terminal."))
        }
        var raw = saved
        // `cfmakeraw`, keeping output processing so a line ends where the
        // terminal expects.
        raw.c_iflag &= ~tcflag_t(IGNBRK | BRKINT | PARMRK | ISTRIP | INLCR | IGNCR | ICRNL | IXON)
        raw.c_lflag &= ~tcflag_t(ECHO | ECHONL | ICANON | ISIG | IEXTEN)
        raw.c_cflag &= ~tcflag_t(CSIZE | PARENB)
        raw.c_cflag |= tcflag_t(CS8)
        withUnsafeMutableBytes(of: &raw.c_cc) { cc in
            cc[Int(VMIN)] = 1
            cc[Int(VTIME)] = 0
        }
        // The handlers first: from the moment the modes change, a signal
        // must end in `restore`.
        guard Self.installSignalPipe(), tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else {
            throw CLIError.message(AppLocalization.string("Could not enter interactive terminal mode."))
        }
        isRaw = true
        // The alternate screen, and no cursor: ncurses's `initscr` and
        // `curs_set(0)`.
        Self.write("\u{1B}[?1049h\u{1B}[?25l")
    }

    deinit {
        restore()
    }

    /// The saved modes and the main screen again. Idempotent.
    func restore() {
        guard isRaw else { return }
        isRaw = false
        Self.write("\u{1B}[?25h\u{1B}[?1049l")
        _ = tcsetattr(STDIN_FILENO, TCSANOW, &saved)
    }

    /// Blocks for the next key, or a signal.
    func readKey() -> ThemeBrowserKey {
        while true {
            if let next = ThemeBrowserKeys.next(pending, complete: false) {
                pending.removeFirst(next.length)
                return next.key
            }
            // A partial escape sequence: wait briefly for its rest, and
            // decide without it if it does not come.
            let timeout: Int32 = pending.isEmpty ? -1 : Self.escapeDelay
            switch wait(timeout: timeout) {
            case .input(let bytes):
                pending += bytes
            case .endOfInput:
                return .cancel
            case .timedOut:
                if let next = ThemeBrowserKeys.next(pending, complete: true) {
                    pending.removeFirst(next.length)
                    return next.key
                }
                pending.removeAll()
            case .signal(let number):
                if number == SIGWINCH { return .resize }
                endingSignal = number
                return .cancel
            }
        }
    }

    private enum Event {
        case input([UInt8])
        case endOfInput
        case timedOut
        case signal(Int32)
    }

    private func wait(timeout: Int32) -> Event {
        var descriptors = [
            pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
            pollfd(fd: signalPipe.read, events: Int16(POLLIN), revents: 0),
        ]
        while true {
            let ready = poll(&descriptors, 2, timeout)
            if ready < 0 {
                if errno == EINTR { continue }
                return .endOfInput
            }
            if ready == 0 { return .timedOut }
            if descriptors[1].revents & Int16(POLLIN) != 0 {
                var number: UInt8 = 0
                if Glibc.read(signalPipe.read, &number, 1) == 1 { return .signal(Int32(number)) }
            }
            if descriptors[0].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
                var buffer = [UInt8](repeating: 0, count: 256)
                let count = Glibc.read(STDIN_FILENO, &buffer, buffer.count)
                if count > 0 { return .input(Array(buffer.prefix(count))) }
                if count < 0, errno == EINTR || errno == EAGAIN { continue }
                return .endOfInput
            }
        }
    }

    /// Straight to the descriptor, errors ignored: once the pane has hung
    /// up, a write fails, and the browser still has its cancel to send.
    static func write(_ string: String) {
        let bytes = Array(string.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { Glibc.write(STDOUT_FILENO, $0.baseAddress, $0.count) }
            if written > 0 {
                offset += written
            } else if written < 0, errno == EINTR {
                continue
            } else {
                return
            }
        }
    }

    static func size() -> (columns: Int, rows: Int) {
        var size = winsize()
        guard ioctl(STDOUT_FILENO, UInt(TIOCGWINSZ), &size) == 0 else { return (80, 24) }
        return (max(20, Int(size.ws_col)), max(10, Int(size.ws_row)))
    }

    // MARK: Signals

    private static func installSignalPipe() -> Bool {
        if signalPipe.write >= 0 { return true }
        var descriptors: [Int32] = [-1, -1]
        guard pipe(&descriptors) == 0 else { return false }
        for descriptor in descriptors {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
            _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        }
        signalPipe = (descriptors[0], descriptors[1])
        for number in handledSignals {
            var action = sigaction()
            action.__sigaction_handler.sa_handler = forwardSignal
            sigemptyset(&action.sa_mask)
            action.sa_flags = SA_RESTART
            sigaction(number, &action, nil)
        }
        return true
    }
}

/// The pipe `forwardSignal` writes to and `RawTerminal` reads.
nonisolated(unsafe) private var signalPipe: (read: Int32, write: Int32) = (-1, -1)

/// Async-signal-safe: one `write`.
private nonisolated func forwardSignal(_ number: Int32) {
    var byte = UInt8(truncatingIfNeeded: number)
    _ = Glibc.write(signalPipe.write, &byte, 1)
}
