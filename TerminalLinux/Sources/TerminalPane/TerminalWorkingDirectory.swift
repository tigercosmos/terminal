//
//  TerminalWorkingDirectory.swift
//  TerminalLinux
//

import Foundation

/// A working directory a shell reported with OSC 7, after the host check the
/// bridge's header asks for.
///
/// The bridge delivers `host\0path` when the shell named a machine and the
/// bare path when it did not. A path is only this machine's when the host is
/// absent, `localhost`, or one of this machine's names; anything else belongs
/// to the machine the shell named — usually the far end of ssh — and must
/// never be resolved here.
///
/// Whether a mismatched name really means "remote" is the session's call:
/// `parse` reports what was said and whether the name is one of ours, and
/// `resolve` makes that call the way the macOS `TerminalSession` does, given
/// whether the pane is inside ssh.
public nonisolated struct TerminalWorkingDirectory: Equatable, Sendable {
    public var path: String
    /// The machine the shell named; nil when it named none.
    public var host: String?
    /// True when the path can be taken as this machine's: no host, or a host
    /// that is one of `localHostNames`, and an absolute path.
    public var isLocal: Bool

    public init(path: String, host: String?, isLocal: Bool) {
        self.path = path
        self.host = host
        self.isLocal = isLocal
    }

    /// Decodes the bridge's payload. Nil for an empty path. A local report
    /// whose path is not absolute is kept but not marked local: no relative
    /// path can be resolved correctly from here.
    public static func parse(_ payload: String, localHostNames: Set<String>) -> Self? {
        let fields = payload.split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false)
        let host = fields.count == 2 ? String(fields[0]) : nil
        let path = fields.count == 2 ? String(fields[1]) : payload
        guard !path.isEmpty else { return nil }
        let namesThisMachine = host.map { isLocal(host: $0, localHostNames: localHostNames) } ?? true
        return Self(path: path, host: host, isLocal: namesThisMachine && path.hasPrefix("/"))
    }

    /// The session's call on a report, the macOS `TerminalSession`'s.
    ///
    /// Outside ssh every report is this machine's, whatever host it names: a
    /// shell captures its hostname when it starts and the machine can be
    /// renamed under it, so a foreign name is at least as likely to be this
    /// machine under a name it no longer uses — and believing it would freeze
    /// a local shell's directory. Being inside ssh is the fact that settles
    /// it. Then a report comes from the far end, and is never local, whatever
    /// host it names: the far end chooses the name, and a hostile server can
    /// claim this machine's own to have a local path opened here. Ssh back
    /// to this machine loses only the local directory for new panes. macOS
    /// believes an exact match of this machine's name inside ssh; this is
    /// stricter on purpose.
    ///
    /// A report naming no host is the shell's own, and local, outside ssh.
    /// Inside ssh it is nil — ignored, as the model's `TerminalSession`
    /// ignores it: it comes from whatever runs on the far end, and taking it
    /// as local would let a remote program choose this machine's directory
    /// and stop the pane polling `/proc` for its own. macOS takes it as
    /// local even then; this is stricter on purpose.
    ///
    /// The result is local only for an absolute path, as with `parse`.
    public static func resolve(_ payload: String, localHostNames: Set<String>, insideSSH: Bool) -> Self? {
        guard var directory = parse(payload, localHostNames: localHostNames) else { return nil }
        guard let host = directory.host, !host.isEmpty else { return insideSSH ? nil : directory }
        directory.isLocal = !insideSSH && directory.path.hasPrefix("/")
        return directory
    }

    /// Whether `host` names this machine. Case-insensitive, as DNS names are,
    /// and a short name matches a fully qualified one either way round: a
    /// shell may report `box` where the kernel says `box.example.com`.
    public static func isLocal(host: String, localHostNames: Set<String>) -> Bool {
        let name = host.lowercased()
        if name.isEmpty || name == "localhost" { return true }
        let short = name.split(separator: ".").first.map(String.init) ?? name
        return localHostNames.contains { candidate in
            let candidate = candidate.lowercased()
            let candidateShort = candidate.split(separator: ".").first.map(String.init) ?? candidate
            return candidate == name || candidateShort == short && (candidate == short || candidateShort == name)
        }
    }

    /// Whether this is the pane's own shell reporting where it is, arriving
    /// after a command it started has taken the terminal.
    ///
    /// The shell prints OSC 7 at its prompt, and a line typed before that
    /// prompt was read here — type-ahead, a paste, a script, the automation
    /// socket — is run at once: by the time the report is handled, the
    /// command's process is in front. When that command is ssh, the report
    /// would be taken for the far end's, and the panels would look on the
    /// host for a directory of this machine; a far end that reports
    /// nothing never corrects it. The shell's report names this machine and
    /// the directory the shell is in, which `shellDirectory` (the shell's
    /// `/proc/<pid>/cwd`) shows — a far end naming both is naming nothing
    /// new. A report naming no host never counts: inside ssh it is ignored
    /// anyway (`resolve`).
    public func isShellsOwn(shellDirectory: String?, localHostNames: Set<String>) -> Bool {
        guard let host, !host.isEmpty, let shellDirectory,
              Self.isLocal(host: host, localHostNames: localHostNames) else { return false }
        return path == shellDirectory
    }

    /// This machine's names as the kernel reports them: `gethostname`, plus
    /// `localhost`. Read once per pane; a rename is caught when the next pane
    /// opens, which is as soon as a shell started afterwards could know it.
    public static func currentHostNames() -> Set<String> {
        var buffer = [CChar](repeating: 0, count: 256)
        var names: Set<String> = ["localhost"]
        if gethostname(&buffer, buffer.count - 1) == 0 {
            let name = String(cString: buffer)
            if !name.isEmpty { names.insert(name) }
        }
        return names
    }
}
