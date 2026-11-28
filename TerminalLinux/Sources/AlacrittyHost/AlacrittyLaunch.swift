//
//  AlacrittyLaunch.swift
//  TerminalLinux
//

import CTerminalAlacritty
import Foundation

/// What a new session runs in its PTY. The same shape as the macOS app's
/// `TerminalLaunch`, minus the command-line form only Ghostty needs.
public nonisolated struct AlacrittyLaunch: Sendable {
    /// Program to exec, and the arguments after argv[0].
    public var program: String
    public var arguments: [String]
    public var workingDirectory: String
    /// Added to the environment the shell inherits from this process. The
    /// bridge sets no `TERM`; pass `TERM=xterm-256color` and
    /// `COLORTERM=truecolor` as the macOS app does.
    public var environment: [String: String]

    public init(
        program: String,
        arguments: [String] = [],
        workingDirectory: String,
        environment: [String: String] = [:]
    ) {
        self.program = program
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
    }

    /// Builds a `TerminalConfig` whose C strings stay alive for the call. The
    /// bridge copies everything it needs before `terminal_alacritty_new`
    /// returns, so nothing here has to outlive `body`.
    func withCConfig<T>(
        grid: AlacrittyGridSize,
        cell: AlacrittyCellSize,
        scrollbackLines: Int,
        cursorShape: UInt8,
        cursorBlinking: Bool,
        _ body: (UnsafePointer<TerminalConfig>) -> T
    ) -> T {
        let programCopy = strdup(program)
        let directoryCopy = strdup(workingDirectory)
        let argumentCopies = arguments.map { strdup($0) }
        let environmentCopies = environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            free(programCopy)
            free(directoryCopy)
            argumentCopies.forEach { free($0) }
            environmentCopies.forEach { free($0) }
        }

        var argumentPointers = argumentCopies.map { UnsafePointer($0) }
        var environmentPointers = environmentCopies.map { UnsafePointer($0) }

        return argumentPointers.withUnsafeMutableBufferPointer { argv in
            environmentPointers.withUnsafeMutableBufferPointer { envp in
                var config = TerminalConfig(
                    shell: programCopy,
                    args: argv.baseAddress,
                    args_len: argv.count,
                    working_directory: directoryCopy,
                    env: envp.baseAddress,
                    env_len: envp.count,
                    columns: UInt16(clamping: grid.columns),
                    rows: UInt16(clamping: grid.rows),
                    cell_width: UInt16(clamping: cell.width),
                    cell_height: UInt16(clamping: cell.height),
                    scrollback_lines: scrollbackLines,
                    cursor_shape: cursorShape,
                    cursor_blinking: cursorBlinking
                )
                return withUnsafePointer(to: &config) { body($0) }
            }
        }
    }
}

/// A grid in cells.
public nonisolated struct AlacrittyGridSize: Equatable, Sendable {
    public var columns: Int
    public var rows: Int

    public init(columns: Int, rows: Int) {
        self.columns = columns
        self.rows = rows
    }
}

/// One cell in device pixels. The bridge only uses it to answer the text-area
/// size queries (CSI 14 t) and to size Kitty images; layout is the host's.
public nonisolated struct AlacrittyCellSize: Equatable, Sendable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

extension AlacrittyPalette {
    /// The xterm palette over a dark default. The macOS app derives its
    /// palette from `Theme`; until that is shared, a Linux host starts here.
    public nonisolated static func xtermDefault(
        foreground: UInt32 = 0xd8d8d8,
        background: UInt32 = 0x1e1e1e,
        cursor: UInt32 = 0xd8d8d8
    ) -> AlacrittyPalette {
        var palette = AlacrittyPalette()
        withUnsafeMutableBytes(of: &palette.palette) { raw in
            let entries = raw.bindMemory(to: UInt32.self)
            for index in 0..<256 {
                entries[index] = xtermColor(index)
            }
        }
        palette.foreground = foreground
        palette.background = background
        palette.cursor = cursor
        return palette
    }

    /// The xterm 256-color palette: 16 ANSI colors, a 6×6×6 cube, then a
    /// 24-step ramp. Copied from `AlacrittyTheme.defaultPalette` in the app.
    nonisolated static func xtermColor(_ index: Int) -> UInt32 {
        switch index {
        case 0..<16:
            let base: [UInt32] = [
                0x000000, 0xcd0000, 0x00cd00, 0xcdcd00, 0x0000ee, 0xcd00cd, 0x00cdcd, 0xe5e5e5,
                0x7f7f7f, 0xff0000, 0x00ff00, 0xffff00, 0x5c5cff, 0xff00ff, 0x00ffff, 0xffffff,
            ]
            return base[index]
        case 16..<232:
            let value = index - 16
            let steps: [UInt32] = [0, 95, 135, 175, 215, 255]
            let red = steps[(value / 36) % 6]
            let green = steps[(value / 6) % 6]
            let blue = steps[value % 6]
            return (red << 16) | (green << 8) | blue
        default:
            let level = UInt32(8 + (index - 232) * 10)
            return (level << 16) | (level << 8) | level
        }
    }
}
