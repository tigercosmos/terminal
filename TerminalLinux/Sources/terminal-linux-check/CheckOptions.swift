//
//  CheckOptions.swift
//  TerminalLinux
//

import Foundation
import TerminalApp

/// What the check's command line asked for: the flags the app's check had
/// when it was part of `terminal-linux`, unchanged.
///
///     terminal-linux-check --shell-check --nested-display :N [--shots-dir directory]
///                          [--quit-after seconds]
///
/// `SHELL_CHECK_ONLY` picks the shell check's steps (`ShellCheck.isSelected`).
struct CheckOptions {
    var shellCheck = false
    /// Where the shell check writes its screenshots; none without it.
    var shotsDirectory: String?
    /// The bound on the whole check, as the app's `--quit-after` takes it
    /// (`AppOptions.seconds`): finite, and at most a day.
    var quitAfter: Double?
    /// The nested X server the check may take the selections of and send
    /// real input to.
    var nestedDisplay: String?
    /// Anything else on the command line, which the check refuses.
    var unknownArguments: [String] = []
    /// Flags with no value after them — the end of the line, or another
    /// flag where it should be — or, for `--quit-after`, one that is no
    /// number of seconds. Refused too: a bound that never fires, or a flag
    /// taken for a directory, would make the run mean something else.
    var invalidValues: [String] = []

    /// Flags followed by a value.
    private static let valueFlags: Set<String> = ["--shots-dir", "--quit-after", "--nested-display"]

    init(_ arguments: [String]) {
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if Self.valueFlags.contains(argument) {
                // A flag is never a value, so the flag after one with its
                // value missing still counts.
                guard let value = AppOptions.value(at: index, in: arguments) else {
                    invalidValues.append(argument)
                    continue
                }
                index += 1
                switch argument {
                case "--shots-dir": shotsDirectory = value
                case "--quit-after":
                    quitAfter = AppOptions.seconds(value)
                    if quitAfter == nil { invalidValues.append(argument) }
                case "--nested-display": nestedDisplay = value
                default: break
                }
                continue
            }
            switch argument {
            case "--shell-check": shellCheck = true
            default: unknownArguments.append(argument)
            }
        }
    }

    /// What is wrong with the command line, as the line to print; nil when
    /// nothing is.
    var refusal: String? {
        if let flag = invalidValues.first {
            return flag == "--quit-after"
                ? "“--quit-after” needs a number of seconds from 0 to \(Int(AppOptions.quitAfterRange.upperBound))"
                : "“\(flag)” needs a value"
        }
        return unknownArguments.first.map { "unknown argument “\($0)”" }
    }
}
