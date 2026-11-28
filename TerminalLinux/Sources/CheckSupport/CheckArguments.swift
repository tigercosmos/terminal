//
//  CheckArguments.swift
//  TerminalLinux
//

import Foundation

/// A check's command line: flags followed by their value, which a check
/// reads by name. A flag with nothing after it has no value.
package enum CheckArguments {
    package static func value(after flag: String, in arguments: [String] = CommandLine.arguments) -> String? {
        arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    }
}
