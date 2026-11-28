//
//  AutomationFixtureTests.swift
//  TerminalCore
//

import Foundation
import Testing

@testable import TerminalCore
import TerminalCoreFixtures

/// The automation cases in `Tests/Fixtures/Automation` are well formed —
/// every request is one TerminalCore's types carry, every word they use is
/// in the contract's vocabulary — and the shape language they are checked
/// with means what `AutomationFixtures.swift` says. Each frontend replays
/// the cases against its own router.
struct AutomationFixtureTests {
    @Test func everyCaseIsARequestTheProtocolCarries() throws {
        let fixture = try AutomationFixture.load()
        #expect(!fixture.cases.isEmpty)
        for item in fixture.cases {
            // Exactly one expectation, and either a raw line or a method.
            #expect((item.result == nil) != (item.error == nil), "\(item.name)")
            #expect((item.raw == nil) != (item.method == nil), "\(item.name)")
            if let raw = item.raw {
                #expect(item.caller == nil && item.given.isEmpty && item.params.isEmpty, "\(item.name)")
                #expect(raw.bytes.last == 0x0A, "\(item.name)")
                continue
            }
            let request = KeroAutomationRequest(
                version: item.version, id: item.name, method: item.method ?? "", token: "t", terminalID: "",
                params: item.params
            )
            let decoded = try JSONDecoder().decode(
                KeroAutomationRequest.self, from: JSONEncoder().encode(request)
            )
            #expect(decoded.method == item.method && decoded.params == item.params, "\(item.name)")
        }
    }

    @Test func everyCaseSpeaksTheContractsVocabulary() throws {
        let fixture = try AutomationFixture.load()
        var names = Set<String>()
        for item in fixture.cases {
            #expect(names.insert(item.name).inserted, "\(item.name) is named twice")
            if let caller = item.caller { #expect(fixture.callers.contains(caller), "\(item.name): \(caller)") }
            for given in item.given { #expect(fixture.givens.contains(given), "\(item.name): \(given)") }
            if let error = item.error { #expect(fixture.errors.contains(error), "\(item.name): \(error)") }
            for word in Self.dollarWords(in: .object(item.params)) {
                #expect(fixture.placeholders.contains(word), "\(item.name): \(word)")
            }
            if let result = item.result {
                for name in fixture.shapeNames(in: result).subtracting(AutomationFixture.types) {
                    #expect(fixture.shapes[name] != nil, "\(item.name): no shape \(name)")
                }
            }
        }
        for (name, shape) in fixture.shapes {
            for used in fixture.shapeNames(in: shape).subtracting(AutomationFixture.types) {
                #expect(fixture.shapes[used] != nil, "shape \(name) names \(used)")
            }
        }
    }

    /// Every method the routers answer has a case that succeeds, and the
    /// error codes the cases use are all the contract lists but the ones no
    /// replay can produce on demand.
    @Test func everyMethodSucceedsSomewhereAndEveryErrorIsShown() throws {
        let fixture = try AutomationFixture.load()
        let succeeding = Set(fixture.cases.filter { $0.result != nil }.compactMap(\.method))
        #expect(succeeding == [
            "protocol.info", "pane.current", "pane.list", "pane.get", "pane.split", "pane.run", "pane.send",
            "pane.read", "agent.list", "agent.get", "agent.start", "agent.prompt", "agent.report",
            "agent.subagents", "app.openProject", "theme.list", "theme.preview", "theme.save", "theme.cancel",
            "debug.state",
        ])
        let shown = Set(fixture.cases.compactMap(\.error))
        // A socket at its client limit, a write that fails mid-request, an
        // answer over a mebibyte and a macOS read that throws: each tested
        // where it can be forced (Linux SocketTests, ResponseBoundsTests).
        #expect(fixture.errors.subtracting(shown) == ["response_too_large", "read_failed", "transport_error"])
    }

    // MARK: - The shape language

    @Test func typesLiteralsAndUnionsMatch() throws {
        let fixture = try AutomationFixture.load()
        let id = KeroJSONValue.string(UUID().uuidString)
        #expect(fixture.mismatch(id, .string("<uuid>")) == nil)
        #expect(fixture.mismatch(.string("pane-1"), .string("<uuid>")) != nil)
        #expect(fixture.mismatch(.null, .string("<uuid|null>")) == nil)
        #expect(fixture.mismatch(.number(1), .string("<string|null>")) != nil)
        #expect(fixture.mismatch(.number(80), .number(80)) == nil)
        #expect(fixture.mismatch(.number(81), .number(80)) != nil)
        #expect(fixture.mismatch(.string("terminal"), .string("terminal")) == nil)
        #expect(fixture.mismatch(.string("file"), .string("terminal")) != nil)
        #expect(fixture.mismatch(.string("idle"), .string("<phase>")) == nil)
        #expect(fixture.mismatch(.string("thinking"), .string("<phase>")) != nil)
        #expect(fixture.mismatch(.string("cursor-agent"), .string("<agent-kind>")) == nil)
    }

    @Test func objectsHaveExactlyTheirKeys() throws {
        let fixture = try AutomationFixture.load()
        let shape = KeroJSONValue.object(["a": .string("<string>"), "b": .string("<bool>")])
        #expect(fixture.mismatch(.object(["a": .string("x"), "b": .bool(true)]), shape) == nil)
        let missing = try #require(fixture.mismatch(.object(["a": .string("x")]), shape))
        #expect(missing.contains("missing [\"b\"]"))
        let extra = try #require(fixture.mismatch(.object(["a": .string("x"), "b": .bool(true), "c": .null]), shape))
        #expect(extra.contains("unexpected [\"c\"]"))
        let nested = try #require(fixture.mismatch(.object(["a": .number(1), "b": .bool(true)]), shape))
        #expect(nested.hasPrefix("result.a:"))
    }

    @Test func arraysAreNonEmptyEmptyOrAnyLength() throws {
        let fixture = try AutomationFixture.load()
        let one = KeroJSONValue.array([.string("<number>")])
        #expect(fixture.mismatch(.array([.number(1), .number(2)]), one) == nil)
        #expect(fixture.mismatch(.array([]), one) != nil)
        #expect(fixture.mismatch(.array([.number(1), .string("x")]), one) != nil)
        #expect(fixture.mismatch(.array([]), .array([])) == nil)
        #expect(fixture.mismatch(.array([.null]), .array([])) != nil)
        let any = KeroJSONValue.object(["<array-of>": .string("<number>")])
        #expect(fixture.mismatch(.array([]), any) == nil)
        #expect(fixture.mismatch(.array([.bool(true)]), any) != nil)
    }

    /// A pane snapshot the way both routers build one matches the named
    /// shape the cases use for it.
    @Test func aPaneSnapshotMatchesTheTerminalPaneShape() throws {
        let fixture = try AutomationFixture.load()
        let id = { KeroJSONValue.string(UUID().uuidString) }
        var pane: [String: KeroJSONValue] = [
            "project_id": id(), "project_name": .string("Project 1"), "tab_id": id(), "pane_id": id(),
            "content": .string("terminal"), "title": .string("zsh"), "is_caller": .bool(true),
            "is_focused": .bool(true), "terminal_id": id(), "cwd": .string("/"), "shell_available": .bool(true),
            "exited": .bool(false), "agent": .null,
        ]
        #expect(fixture.mismatch(.object(pane), .string("<terminal-pane>")) == nil)
        pane["agent"] = .object([
            "alias": .string("a1"), "kind": .string("claude"), "state": .string("working"),
            "authority": .string("command"), "reason": .string(""), "updated_at": .string("2026-11-27T00:00:00Z"),
            "process_id": .null, "remote_host": .null, "integration_status": .null,
            "integration_restart_required": .bool(false), "unseen": .bool(false), "subagents": .array([]),
        ])
        #expect(fixture.mismatch(.object(pane), .string("<terminal-pane>")) == nil)
        #expect(fixture.mismatch(.object(pane), .string("<agent-pane>")) == nil)
        pane["agent"] = .null
        #expect(fixture.mismatch(.object(pane), .string("<agent-pane>")) != nil)
    }

    @Test func placeholdersAreResolvedWhereverTheyAre() throws {
        let fixture = try AutomationFixture.load()
        let params: [String: KeroJSONValue] = [
            "pane_id": .string("$pane.other"), "directories": .array([.string("$dir.existing")]),
            "nested": .object(["pid": .string("$pid.self")]), "plain": .string("$not-a-placeholder"),
        ]
        let resolved = fixture.resolving(params) { word in
            ["$pane.other": .string("P"), "$dir.existing": .string("/d"), "$pid.self": .number(7)][word]
        }
        #expect(resolved["pane_id"] == .string("P"))
        #expect(resolved["directories"] == .array([.string("/d")]))
        #expect(resolved["nested"] == .object(["pid": .number(7)]))
        #expect(resolved["plain"] == .string("$not-a-placeholder"))
    }

    /// Strings that look like placeholders, so a misspelt one is caught.
    private static func dollarWords(in value: KeroJSONValue) -> Set<String> {
        switch value {
        case .string(let string): string.hasPrefix("$") ? [string] : []
        case .array(let values): values.reduce(into: []) { $0.formUnion(dollarWords(in: $1)) }
        case .object(let fields): fields.values.reduce(into: []) { $0.formUnion(dollarWords(in: $1)) }
        default: []
        }
    }
}
