//
//  AutomationCapabilities.swift
//  TerminalLinux
//
//  The capability table of terminal/TerminalCLIService.swift at c8401e4.
//

import Foundation
import WorkspaceModel

/// Who a request speaks for, once its token has been checked.
enum AutomationCaller {
    /// A terminal's own capability: everything in that terminal's project,
    /// nothing outside it — the macOS scope.
    case terminal(TerminalSession)
    /// The per-launch secret every pane carries as `TERMINAL_CLI_TOKEN`:
    /// opening a project and listing themes, what that secret authorizes on
    /// macOS, and nothing that reads or types into a pane.
    case launcher
    /// The driver bridge of an armed debug build: the whole workspace and
    /// `debug.state`, for end-to-end checks run from outside any pane.
    case driver
}

/// The secrets the service hands out and the table that checks them.
///
/// Three kinds, kept apart as macOS keeps its two channels apart:
/// - one **capability per terminal**, issued each time a shell's
///   environment is built, resolving to that one session and revoked when
///   it ends (here: when the session is gone or has exited, checked at
///   every use, since the model has no close callback for this module);
/// - the **launch secret**, one per app run;
/// - the **driver secret**, made only when the build is armed.
///
/// Every secret is 256 random bits from the system's generator, as hex.
/// Over a private, peer-checked socket a bearer token needs no signature:
/// macOS signs because its channel is a broadcast that every process can
/// observe and replay, and nothing observes this one. A request no longer
/// carries a nonce for the same reason.
final class AutomationCapabilities {
    let launchSecret = AutomationCapabilities.makeSecret()
    let driverSecret: String?

    private struct Grant {
        let sessionID: UUID
        weak var session: TerminalSession?
    }

    private var grants: [String: Grant] = [:]

    init(armed: Bool) {
        driverSecret = armed ? Self.makeSecret() : nil
    }

    /// A fresh capability for `session`. Each call issues another, as on
    /// macOS; all of them end with the session.
    func issue(for session: TerminalSession) -> String {
        prune()
        let token = Self.makeSecret()
        grants[token] = Grant(sessionID: session.id, session: session)
        return token
    }

    /// The caller `token` speaks for, or nil. A terminal capability only
    /// counts together with the session it was issued to, as on macOS: a
    /// token copied into another terminal's environment does not let that
    /// terminal claim to be the first.
    ///
    /// The grants are compared one by one with `equal`, never looked up by
    /// hash: a dictionary lookup's time depends on the token's bytes, and
    /// every secret here is compared in time that does not. The table holds
    /// one entry per shell started, pruned as they end, so a walk is cheap.
    func caller(token: String, terminalID: String) -> AutomationCaller? {
        // The server already refuses any other length before the request
        // reaches the main actor (`hasSecretLength`); checked again here
        // for a caller that routes directly.
        guard Self.hasSecretLength(token) else { return nil }
        if let driverSecret, Self.equal(token, driverSecret) { return .driver }
        if Self.equal(token, launchSecret) { return .launcher }
        var match: Grant?
        for (candidate, grant) in grants where Self.equal(token, candidate) { match = grant }
        guard let grant = match, let session = grant.session, !session.hasExited,
              UUID(uuidString: terminalID) == grant.sessionID
        else { return nil }
        return .terminal(session)
    }

    /// Drops capabilities whose session is gone or has exited.
    func prune() {
        grants = grants.filter { $0.value.session.map { !$0.hasExited } ?? false }
    }

    var grantCount: Int { grants.count }

    // MARK: - Secrets

    static func makeSecret() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<4).map { _ in String(format: "%016llx", generator.next() as UInt64) }.joined()
    }

    /// Every secret's length in UTF-8 bytes: four 64-bit numbers in hex.
    nonisolated static let secretLength = 64

    /// Whether `token` could be a secret at all, by its length alone — what
    /// the server checks on its own thread before a request is handed to
    /// the main actor, so a client sending megabyte tokens costs the main
    /// loop nothing. The length is no secret: every one shares it.
    nonisolated static func hasSecretLength(_ token: String) -> Bool {
        token.utf8.count == secretLength
    }

    /// Compares two secrets in time that depends only on their lengths, so
    /// a client cannot learn one a prefix at a time. A length that differs
    /// returns at once, before anything is copied; that gives away only the
    /// length, which every secret shares (`secretLength`).
    nonisolated static func equal(_ first: String, _ second: String) -> Bool {
        guard first.utf8.count == second.utf8.count else { return false }
        let left = Array(first.utf8)
        let right = Array(second.utf8)
        var difference: UInt8 = 0
        for index in left.indices { difference |= left[index] ^ right[index] }
        return difference == 0
    }
}
