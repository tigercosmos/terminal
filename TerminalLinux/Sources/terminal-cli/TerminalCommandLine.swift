//
//  TerminalCommandLine.swift
//  TerminalLinux
//
//  Ported from terminal/TerminalCommandLine.swift at c8401e4; the theme
//  browser is `ThemeBrowser.swift`.
//

import Foundation
import TerminalCore
import TerminalResources

private func printHelp() {
    // The macOS text, word for word, so `terminal +help` reads the same and
    // the catalog's translation applies.
    print(
        AppLocalization.string("""
        Usage:
          terminal
          terminal <command> [arguments...]
          terminal +themes [--dark | --light]
          terminal +themes --list [--dark | --light]
          terminal +pane <command> [options]
          terminal +agent <command> [options]
          terminal +help

        With no arguments, terminal creates a project with a normal login shell.
        An argv creates a project whose first terminal runs it directly.

        +themes browses Terminal's themes in the terminal. Moving through the list
        previews the theme across the whole app; Return saves it and Esc
        restores the previous theme.

        +pane provides project-scoped terminal layout, input, viewport reads,
        and output waits. +agent adds recognized-agent start, guarded prompts,
        lifecycle waits, result reads, and an installable, auto-updating
        skill for compatible coding agents. Run either command with --help for
        its complete contract.
        """)
    )
}

private func run() throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
    if arguments == ["+help"] {
        printHelp()
        return
    }
    #if DEBUG
    if arguments.first == "+automation" {
        try runAutomation(Array(arguments.dropFirst()))
        return
    }
    #endif

    if arguments.first == "+pane" || arguments.first == "+agent" {
        try KeroAutomationCommandLine.run(namespace: arguments[0], arguments: Array(arguments.dropFirst()))
        return
    }

    if arguments.first != "+themes" {
        if let command = arguments.first, command.hasPrefix("+") {
            throw CLIError.message(AppLocalization.string("Unknown Terminal command “\(command)”. Run `terminal +help`."))
        }
        try AppConnection().createProject(arguments: arguments)
        return
    }

    var requestedAppearance: ThemeAppearance?
    var listOnly = false
    for argument in arguments.dropFirst() {
        switch argument {
        case "--dark":
            guard requestedAppearance != .light else {
                throw CLIError.message(AppLocalization.string("Choose only one of --dark and --light."))
            }
            requestedAppearance = .dark
        case "--light":
            guard requestedAppearance != .dark else {
                throw CLIError.message(AppLocalization.string("Choose only one of --dark and --light."))
            }
            requestedAppearance = .light
        case "--list":
            listOnly = true
        case "--help", "-h":
            printHelp()
            return
        default:
            throw CLIError.message(AppLocalization.string("Unknown option “\(argument)”. Run `terminal +themes --help`."))
        }
    }

    let connection = try AppConnection()
    let state = try ThemeState(connection.themeCatalog())
    let appearance = requestedAppearance ?? state.appearance

    if listOnly {
        for theme in state.themes where theme.appearance == appearance {
            print(theme.name)
        }
        return
    }

    let browser = ThemeBrowser(connection: connection, state: state, initialAppearance: requestedAppearance)
    let saved = try browser.run()
    // A hangup or termination signal ended the browser as a cancel; the
    // exit status still says which, as macOS's handlers report it.
    if let signal = browser.endingSignal { exit(128 + signal) }
    if let saved {
        print(AppLocalization.string("Saved \(saved.theme) as Terminal's \(saved.appearance.title) theme."))
    }
}

#if DEBUG
/// `terminal +automation queryState`: the workspace as JSON, through the
/// driver bridge — the one macOS `+automation` action with a Linux
/// counterpart (`debug.state`); the rest are `+pane` commands here. Not
/// localized: debug-only developer text, as on macOS.
private func runAutomation(_ arguments: [String]) throws {
    guard arguments == ["queryState"] else {
        throw CLIError.message("Usage: terminal +automation <queryState>")
    }
    let state = try AppConnection().automationRequest(method: "debug.state")
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    print(String(decoding: try encoder.encode(state), as: UTF8.self))
}
#endif

enum TerminalCommandLine {
    /// The macOS exit codes: 0, or 1 with `terminal: <reason>` on stderr.
    /// macOS also installs signal handlers that restore the terminal from
    /// ncurses; here `RawTerminal` handles the signals itself while the
    /// browser has the terminal, and the defaults stand otherwise.
    static func main() -> Never {
        do {
            try run()
            exit(0)
        } catch {
            fputs("terminal: \(error)\n", stderr)
            exit(1)
        }
    }
}
