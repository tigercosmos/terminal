//
//  AutomationFixtures.swift
//  TerminalCore
//

import Foundation
import TerminalCore

/// The automation protocol as executable cases: for each method a request
/// and the shape of its answer, and each error it can give, in
/// `Automation/cases-*.json`, with the vocabulary they are written in —
/// named shapes, callers, givens, placeholders, error codes — in
/// `Automation/contract.json`. The request, response and error types are
/// TerminalCore's; the routers, the method switches and the command-line
/// parsers are each frontend's own, so a frontend's tests replay these cases
/// against its router (Linux: `AutomationServiceTests/ContractReplayTests`)
/// and a change to either copy of the protocol fails a test.
///
/// A case names its `caller`, the `given` state to set up first, the
/// `method`, `params` (placeholders such as `$pane.other` stand for values
/// only the running test knows), and either `result`, a shape the answer's
/// result must match, or `error`, the code it must fail with. A case with a
/// `macOS` note is one macOS does not answer over its socket, or answers
/// differently, so a macOS replay skips it.
///
/// Shapes: a string `"<type>"` is a type — `string`, `number`, `bool`,
/// `null`, `uuid`, `object`, `array`, `any`, or a named shape — and
/// `"<a|b>"` either of two; any other string, number, bool or null is that
/// literal. An object has exactly the keys given, each matching its shape. An
/// array of one shape is a non-empty array of matches, `[]` an empty array,
/// `{"<array-of>": shape}` an array of any length, and `{"<one-of>": [...]}`
/// one of the listed literals. The named shapes `phase`, `authority` and
/// `agent-kind` are the protocol's names: `Agent/phases.json` and
/// `KeroAgentKind`.
///
/// Where the Linux protocol already differs from macOS's — Linux's
/// `TerminalLinux/Sources/AutomationService` against macOS's
/// `terminal/KeroAutomationRouter.swift` and
/// `terminal/TerminalCLIService.swift` at c8401e4 — each a deliberate
/// choice, marked on the cases it shows in:
///
/// | Where | macOS | Linux |
/// |---|---|---|
/// | Opening a project from `terminal` | `openProject`, a signed distributed notification (`TerminalCLIProtocol`); nothing answers | `app.openProject` on the socket with the launch secret, answered with the projects, `invalid_params` or `invalid_directory` |
/// | `app.openProject`'s directory | not checked | must exist, else `invalid_directory`; and a `directories` form, one pinned project per directory |
/// | Theme preview, save, cancel | `preview`, `save`, `cancel` notifications, ignored when wrong | `theme.preview`, `theme.save`, `theme.cancel` on the socket, answered `not_available`, `invalid_params`, `process_not_found`, `unknown_theme`, `preview_replaced`, or `{restored}` |
/// | Theme catalog | `themes.json`, the file `TERMINAL_CLI_STATE` names | `theme.list` on the socket; `not_available` without a catalog |
/// | A preview's owner process | the `pid` the notification names; gone when `kill(pid, 0)` fails, except EPERM | the socket's peer (`SO_PEERCRED`) with its start time, the `pid` parameter unread; gone once it exits, is a zombie, or its PID names another process; only that process's invocation saves or cancels |
/// | Callers | a pane's capability only | also the launch secret (`app.openProject`, `theme.*`) and, in an armed debug build, the driver secret: the whole workspace |
/// | `protocol.info` | `scope` is always `project` | the driver's is `workspace`, its `current_terminal_id` the focused terminal or null |
/// | `debug.state` | none on the socket; `automation.queryState` on the debug-only `TerminalCLIAutomation` bridge | the driver's alone, describing the front window, with `window_index` and `window_count` saying which of how many |
/// | `pane.current` for the driver | — | `pane_not_found` when no pane is focused |
/// | `agent.report`, `agent.subagents` for the driver | — | `terminal_required`: a report is only ever about the caller's own pane |
/// | `pane.read` load | unpaced, on the main thread | paced (`AutomationReadPacer`): a read that would wait over two seconds for its turn is answered `busy`, which `terminal` retries |
/// | `pane.read` of a working full-screen agent | `agent_not_idle`; once settled it pages back through the alternate screen | `agent_not_idle`; once settled it reads the screen and scrollback |
/// | `pane.read` failure | `read_failed` when the transcript cannot be read | never fails a read: a pane without a surface reads empty |
/// | Too many clients | no limit beyond the listen backlog | past 16 at once a connection is answered `busy` and closed |
/// | An answer over 1 MiB | sent whole; the client stops reading and reports an oversized response | `response_too_large` in its place, which the client can read |
/// | The agent integration | always answers: agent state lives on each session | `not_available` for `agent.*` while the agent monitor is not running |
/// | At quit | the socket goes away; clients fail to connect | `unavailable`, also to a request waiting for its turn |
/// | `pane.split`'s `cwd` | a relative path resolves against the app's own working directory | absolute, at most 4 KiB, else `invalid_directory` |
/// | `agent.start`'s `argv` | anything but a list of strings is read as no arguments | `invalid_params` |
/// | Untrusted text in answers | as reported | names, titles and labels at most 1 KiB, paths 4 KiB, reasons 4 KiB, subagent IDs 256 bytes and types 80 bytes; hook text made one line |
public nonisolated struct AutomationFixture: Sendable {
    public struct Case: Decodable, Sendable, CustomStringConvertible {
        /// What a macOS replay needs to know: it skips a case with
        /// `replay: false`, and `why` says how macOS differs.
        public struct MacOS: Decodable, Sendable {
            public let replay: Bool
            public let why: String
        }

        /// Bytes the socket reads before any router: `line`, or `repeat`
        /// of one character `count` times. A newline follows either.
        public struct Raw: Decodable, Sendable {
            public let line: String?
            public let `repeat`: String?
            public let count: Int?

            public var bytes: Data {
                var data = Data((line ?? String(repeating: `repeat` ?? "", count: count ?? 0)).utf8)
                data.append(0x0A)
                return data
            }
        }

        public let name: String
        /// One of `contract.json`'s callers; nil for a `raw` case.
        public let caller: String?
        public let version: Int
        public let given: [String]
        public let method: String?
        public let params: [String: KeroJSONValue]
        public let raw: Raw?
        /// The shape the result must match, for a case that succeeds.
        public let result: KeroJSONValue?
        /// The code the request must fail with, for a case that fails.
        public let error: String?
        public let macOS: MacOS?

        enum CodingKeys: String, CodingKey {
            case name, caller, version, given, method, params, raw, result, error, macOS
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            caller = try container.decodeIfPresent(String.self, forKey: .caller)
            version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
            given = try container.decodeIfPresent([String].self, forKey: .given) ?? []
            method = try container.decodeIfPresent(String.self, forKey: .method)
            params = try container.decodeIfPresent([String: KeroJSONValue].self, forKey: .params) ?? [:]
            raw = try container.decodeIfPresent(Raw.self, forKey: .raw)
            result = try container.decodeIfPresent(KeroJSONValue.self, forKey: .result)
            error = try container.decodeIfPresent(String.self, forKey: .error)
            macOS = try container.decodeIfPresent(MacOS.self, forKey: .macOS)
        }

        public var description: String { name }
    }

    private struct Contract: Decodable {
        let shapes: [String: KeroJSONValue]
        let callers: [String: String]
        let givens: [String: String]
        let placeholders: [String: String]
        let errors: [String: String]
    }

    private struct CaseFile: Decodable {
        let cases: [Case]
    }

    /// The named shapes, the protocol's names among them.
    public let shapes: [String: KeroJSONValue]
    public let callers: Set<String>
    /// Every state a case may ask for; a replay implements each.
    public let givens: Set<String>
    /// Every placeholder a case may use; a replay knows each.
    public let placeholders: Set<String>
    /// Every error code the protocol has.
    public let errors: Set<String>
    /// Every case, file by file in name order.
    public let cases: [Case]

    public static func load() throws -> AutomationFixture {
        let contract = try ContractFixtures.decode(Contract.self, from: "Automation/contract.json")
        let names = try FileManager.default.contentsOfDirectory(
            atPath: ContractFixtures.directory.appendingPathComponent("Automation").path
        ).filter { $0.hasPrefix("cases-") && $0.hasSuffix(".json") }.sorted()
        let cases = try names.flatMap {
            try ContractFixtures.decode(CaseFile.self, from: "Automation/" + $0).cases
        }
        let phases = try AgentPhaseFixture.load()
        var shapes = contract.shapes
        shapes["phase"] = .object(["<one-of>": .array(phases.phases.map(KeroJSONValue.string))])
        shapes["authority"] = .object(["<one-of>": .array(phases.authorities.map(KeroJSONValue.string))])
        shapes["agent-kind"] = .object(["<one-of>": .array(KeroAgentKind.allCases.map { .string($0.rawValue) })])
        return AutomationFixture(
            shapes: shapes, callers: Set(contract.callers.keys), givens: Set(contract.givens.keys),
            placeholders: Set(contract.placeholders.keys), errors: Set(contract.errors.keys), cases: cases
        )
    }

    /// `params` with each placeholder replaced by `resolve`'s value for it,
    /// in objects and arrays too. A placeholder `resolve` has no value for
    /// is left as it is, for the replay to report.
    public func resolving(
        _ params: [String: KeroJSONValue], _ resolve: (String) -> KeroJSONValue?
    ) -> [String: KeroJSONValue] {
        func resolved(_ value: KeroJSONValue) -> KeroJSONValue {
            switch value {
            case .string(let string) where placeholders.contains(string):
                return resolve(string) ?? value
            case .array(let values):
                return .array(values.map(resolved))
            case .object(let fields):
                return .object(fields.mapValues(resolved))
            default:
                return value
            }
        }
        return params.mapValues(resolved)
    }

    /// The placeholders `value` holds, anywhere in it.
    public func placeholders(in value: KeroJSONValue) -> Set<String> {
        switch value {
        case .string(let string): placeholders.contains(string) ? [string] : []
        case .array(let values): values.reduce(into: []) { $0.formUnion(placeholders(in: $1)) }
        case .object(let fields): fields.values.reduce(into: []) { $0.formUnion(placeholders(in: $1)) }
        default: []
        }
    }

    // MARK: - Shapes

    /// Why `value` does not match `shape`, naming where; nil when it does.
    public func mismatch(_ value: KeroJSONValue, _ shape: KeroJSONValue, at path: String = "result") -> String? {
        switch shape {
        case .string(let string) where string.hasPrefix("<") && string.hasSuffix(">"):
            let names = string.dropFirst().dropLast().split(separator: "|").map(String.init)
            var reasons: [String] = []
            for name in names {
                guard let reason = mismatch(value, type: name, at: path) else { return nil }
                reasons.append(reason)
            }
            return reasons.joined(separator: "; ")
        case .object(let fields) where fields.count == 1 && fields["<one-of>"] != nil:
            let allowed = fields["<one-of>"]?.arrayValue ?? []
            return allowed.contains(value) ? nil : "\(path): \(Self.describe(value)) is none of \(Self.describe(.array(allowed)))"
        case .object(let fields) where fields.count == 1 && fields["<array-of>"] != nil:
            guard case .array(let values) = value else { return "\(path): \(Self.describe(value)) is not an array" }
            let element = fields["<array-of>"] ?? .null
            return values.enumerated().lazy.compactMap { self.mismatch($1, element, at: "\(path)[\($0)]") }.first
        case .object(let fields):
            guard case .object(let object) = value else { return "\(path): \(Self.describe(value)) is not an object" }
            let missing = Set(fields.keys).subtracting(object.keys).sorted()
            let extra = Set(object.keys).subtracting(fields.keys).sorted()
            if !missing.isEmpty || !extra.isEmpty {
                return "\(path): missing \(missing), unexpected \(extra)"
            }
            return fields.keys.sorted().lazy.compactMap { key in
                self.mismatch(object[key] ?? .null, fields[key] ?? .null, at: "\(path).\(key)")
            }.first
        case .array(let elements):
            guard case .array(let values) = value else { return "\(path): \(Self.describe(value)) is not an array" }
            if elements.isEmpty {
                return values.isEmpty ? nil : "\(path): \(values.count) elements where none were expected"
            }
            guard elements.count == 1 else {
                return "\(path): an array shape holds one element shape, or none"
            }
            guard !values.isEmpty else { return "\(path): an empty array where elements were expected" }
            return values.enumerated().lazy.compactMap { self.mismatch($1, elements[0], at: "\(path)[\($0)]") }.first
        default:
            return value == shape ? nil : "\(path): \(Self.describe(value)) is not \(Self.describe(shape))"
        }
    }

    private func mismatch(_ value: KeroJSONValue, type name: String, at path: String) -> String? {
        let matches: Bool
        switch name {
        case "string": matches = value.stringValue != nil
        case "number": if case .number = value { matches = true } else { matches = false }
        case "bool": matches = value.boolValue != nil
        case "null": matches = value == .null
        case "uuid": matches = value.stringValue.flatMap(UUID.init(uuidString:)) != nil
        case "object": matches = value.objectValue != nil
        case "array": matches = value.arrayValue != nil
        case "any": matches = true
        default:
            guard let shape = shapes[name] else { return "\(path): no shape named \(name)" }
            return mismatch(value, shape, at: path)
        }
        return matches ? nil : "\(path): \(Self.describe(value)) is not a \(name)"
    }

    /// The named shapes `shape` refers to, its own and theirs.
    public func shapeNames(in shape: KeroJSONValue) -> Set<String> {
        switch shape {
        case .string(let string) where string.hasPrefix("<") && string.hasSuffix(">"):
            return Set(string.dropFirst().dropLast().split(separator: "|").map(String.init))
        case .array(let values):
            return values.reduce(into: []) { $0.formUnion(shapeNames(in: $1)) }
        case .object(let fields) where fields["<one-of>"] != nil:
            return []
        case .object(let fields):
            return fields.values.reduce(into: []) { $0.formUnion(shapeNames(in: $1)) }
        default:
            return []
        }
    }

    /// The built-in type names; every other `<name>` is a named shape.
    public static let types: Set<String> = ["string", "number", "bool", "null", "uuid", "object", "array", "any"]

    /// Short JSON for a failure message: a whole pane snapshot is long.
    static func describe(_ value: KeroJSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let text = (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "?"
        return text.count > 160 ? String(text.prefix(160)) + "…" : text
    }
}
