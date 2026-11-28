//
//  PaneLinkTarget.swift
//  TerminalLinux
//

import Foundation
import TerminalCore

/// A Ctrl-clickable terminal value after it has been resolved against the
/// pane's working directory: the macOS `TerminalLinkTarget`, with the
/// resolution `TerminalSession` does for it.
///
/// One answer for both places a link is acted on — a Ctrl-click and the
/// context menu's link items — so neither offers what the other would refuse.
///
/// Terminal output is untrusted — it comes from remote hosts, files and
/// agents — and the text of an OSC 8 hyperlink is chosen independently of
/// its target, so a link reading `https://…` can carry any URL. Resolution
/// therefore only proves what the value is; what may open without asking is
/// `opensWithoutAsking`, decided on the URL that would really open.
public nonisolated enum PaneLinkTarget: Equatable, Sendable {
    /// A URL with a scheme, other than `file:`.
    case url(URL)
    /// A path or `file:` URL naming a file or directory that exists on this
    /// machine. Revealing one never hands it to an application, so it needs no
    /// confirmation.
    case file(URL)
    /// A path on the host the terminal is ssh'd into, as that host spells
    /// it: absolute, or `~` / `~/…` for the account's home there, which only
    /// the host knows (`hostPath(_:home:)`). Never looked for on this
    /// machine; whether it exists is the host's to say when it is opened.
    case hostFile(String)

    /// Schemes a terminal link may open without asking. Everything else is
    /// confirmed against the URL that would really open.
    public static let directlyOpenableSchemes: Set<String> = ["http", "https", "mailto"]

    /// Classifies `value` printed in a terminal whose foreground job is ssh
    /// to a host Terminal can reach: a path is the host's, never this
    /// machine's, and is offered without asking the disk here — a file of
    /// the same name on this machine says nothing about the host, and one
    /// that is only on the host is the likeliest thing a program there
    /// printed. Nil for anything that is neither a path the host could
    /// resolve nor a URL with a scheme.
    ///
    /// Whether the file is there is not asked now: the menu is built on the
    /// click, and the host is a round trip away. Opening it asks, and a file
    /// that is not there says so in its tab (`FileDocument`'s remote read).
    ///
    /// - Absolute paths stand as they are, and so does a `file:` URL that
    ///   names the host (`namesMachine`): no host, `localhost`, or one of
    ///   `hostNames` — the names the app already knows the host by. A
    ///   `file:` URL naming any other machine is no file here at all.
    /// - `~` and `~/…` stay for the host's home (`hostPath(_:home:)`);
    ///   another account's `~name` is not resolved — only the host's
    ///   database knows it — and gives nil.
    /// - A relative path is joined to `directory`, the remote shell's own
    ///   directory as last established there (`TerminalSession.remoteRoot`);
    ///   nil while that is not known — it would otherwise be guessed.
    /// - A trailing `:line` or `:line:column` is dropped: with no disk to try
    ///   the literal name on first, the diagnostic's form wins, so a file
    ///   whose own name ends in `:12` is not reachable this way.
    public init?(resolvingOnHost value: String, relativeTo directory: String?, hostNames: Set<String> = []) {
        if let path = Self.hostPath(from: value, relativeTo: directory, hostNames: hostNames) {
            self = .hostFile(path)
            return
        }
        guard !Self.isBareFileLocation(value), let url = URL(string: value), url.scheme != nil, !url.isFileURL
        else { return nil }
        self = .url(url)
    }

    /// A `.hostFile` path with a leading `~` put under `home`, the account's
    /// home on the host, and made lexically normal — `.` and `..` taken out
    /// by name, as nothing on this machine can say where the host's links
    /// lead (and Foundation's `standardizingPath` would ask this machine's
    /// disk). Nil when `home` is not absolute or the path is neither
    /// absolute nor under `~`.
    public static func hostPath(_ path: String, home: String) -> String? {
        let absolute: String
        if path == "~" || path.hasPrefix("~/") {
            guard home.hasPrefix("/") else { return nil }
            absolute = home + "/" + path.dropFirst()
        } else {
            absolute = path
        }
        guard absolute.hasPrefix("/") else { return nil }
        var components: [Substring] = []
        for component in absolute.split(separator: "/", omittingEmptySubsequences: true) {
            switch component {
            case ".": continue
            case "..": _ = components.popLast()
            default: components.append(component)
            }
        }
        return "/" + components.joined(separator: "/")
    }

    /// `hostFile`'s path for `value`, or nil when it is no path the host
    /// could resolve; see `init(resolvingOnHost:relativeTo:hostNames:)`.
    private static func hostPath(from value: String, relativeTo directory: String?, hostNames: Set<String>) -> String? {
        let path: String
        if let url = URL(string: value), url.scheme != nil, !isBareFileLocation(value) {
            guard url.isFileURL, namesMachine(url, knownAs: hostNames), url.path.hasPrefix("/") else { return nil }
            path = url.path
        } else {
            path = value.removingPercentEncoding ?? value
        }
        let located = path.replacingOccurrences(of: #"(:[0-9]+){1,2}$"#, with: "", options: .regularExpression)
        guard !located.isEmpty else { return nil }
        // Made normal only once the host has named its home: a `..` here may
        // climb out of it.
        if located == "~" || located.hasPrefix("~/") { return located }
        if located.hasPrefix("~") { return nil }
        if located.hasPrefix("/") { return hostPath(located, home: "/") }
        guard let directory, directory.hasPrefix("/") else { return nil }
        return hostPath(directory + "/" + located, home: "/")
    }

    /// Classifies `value` only after proving a local path exists or a non-file
    /// URL has a scheme, so neither Ctrl-click nor a context menu offers an
    /// action it cannot perform. Nil for anything else.
    ///
    /// - Parameters:
    ///   - directory: What a relative path is resolved against — the pane's
    ///     foreground process's directory, as the shell would resolve it.
    ///     Nil leaves relative paths unresolved.
    ///   - home: What `~` and `~/…` stand for: the app's home, which the
    ///     caller has (`AppPaths.home()`; this piece does not import it).
    ///     Not Foundation's tilde expansion, which on Linux reads the password
    ///     database and ignores `$HOME`, so a link clicked under a throwaway
    ///     `HOME` would reveal the real home's file.
    ///   - hostNames: What a `file:` URL's host may be, besides none and
    ///     `localhost`, and still name this machine: its own name by
    ///     default, which `ls --hyperlink` prints. A `file:` URL naming
    ///     any other machine is no file here — its path is that machine's,
    ///     and the same path here would be a different file. (macOS's
    ///     resolver ignores the host and opens the path here.)
    public init?(
        resolving value: String, relativeTo directory: String?, home: String,
        hostNames: Set<String> = PaneLinkTarget.thisMachinesNames(),
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) {
        if let fileURL = Self.existingFileURL(
            from: value, relativeTo: directory, home: home, hostNames: hostNames, fileExists: fileExists
        ) {
            self = .file(fileURL)
            return
        }
        guard let url = URL(string: value), url.scheme != nil, !url.isFileURL else { return nil }
        self = .url(url)
    }

    /// The URL a browser tab or pane may be opened on, for the context
    /// menu's New Browser Tab and Pane: http and https only. A program
    /// chooses the link, and an OSC 8 link's text need not be its target —
    /// one reading `https://…` may carry `data:text/html,<script>…`, whose
    /// page would run inside the app's own window. Any other scheme is
    /// nothing a browser shows (a `mailto:` would become a web search).
    /// The terminal row of the browser's `BrowserLoadPolicy` table, which
    /// this module cannot import. Nor a URL longer than a browser holds
    /// (`maximumBrowserAddressBytes`): the browser would drop it and open
    /// empty, so it is not offered.
    public var browserURL: URL? {
        guard case .url(let url) = self, let scheme = url.scheme?.lowercased(), Self.browserSchemes.contains(scheme),
              url.absoluteString.utf8.count <= Self.maximumBrowserAddressBytes
        else { return nil }
        return url
    }

    public static let browserSchemes: Set<String> = ["http", "https"]
    /// The longest address, in UTF-8 bytes, a browser opens: WorkspaceModel's
    /// `BrowserTab.maximumAddressBytes`, which this module cannot import —
    /// the end-to-end check's browser step holds the two equal.
    public static let maximumBrowserAddressBytes = 8192

    /// Whether a click may hand this to the desktop without asking.
    public var opensWithoutAsking: Bool {
        guard case .url(let url) = self, let scheme = url.scheme?.lowercased() else { return false }
        return Self.directlyOpenableSchemes.contains(scheme)
    }

    /// Resolves links the way the shell would: `file:` URLs are already
    /// absolute, `~` belongs to the current user, and other paths are relative
    /// to the pane's working directory. Diagnostics commonly append
    /// `:line[:column]`, so the literal path is tried before those numeric
    /// locations are peeled off.
    ///
    /// A bare `main.swift:12:5` also parses as a URL, with the scheme
    /// `main.swift`, so a value shaped like a file location is tried as a
    /// path first; `init` still falls back to the URL when no such file
    /// exists. The macOS resolver lacks this step and confirms it as a URL.
    private static func existingFileURL(
        from value: String, relativeTo directory: String?, home: String, hostNames: Set<String>,
        fileExists: (String) -> Bool
    ) -> URL? {
        let candidate: URL
        if let url = URL(string: value), url.scheme != nil, !isBareFileLocation(value) {
            guard url.isFileURL, namesMachine(url, knownAs: hostNames), url.path.hasPrefix("/") else { return nil }
            // The path alone, so no host travels on into a reveal or an open.
            candidate = URL(fileURLWithPath: url.path)
        } else {
            let decoded = value.removingPercentEncoding ?? value
            let expanded = expandingTilde(decoded, home: home)
            // Still `~…` here — an account the database does not know — it
            // is a name like any other, never one `standardizedFileURL`
            // below may expand: that too reads the database's home.
            if expanded.hasPrefix("~") {
                guard let directory else { return nil }
                candidate = URL(fileURLWithPath: (directory as NSString).appendingPathComponent(expanded))
            } else if expanded.hasPrefix("/") {
                candidate = URL(fileURLWithPath: expanded)
            } else {
                guard let directory else { return nil }
                candidate = URL(
                    fileURLWithPath: expanded,
                    relativeTo: URL(fileURLWithPath: directory, isDirectory: true)
                )
            }
        }

        var url = candidate.standardizedFileURL
        while true {
            if fileExists(url.path) { return url }
            let stripped = url.path.replacingOccurrences(
                of: #":\d+$"#, with: "", options: .regularExpression
            )
            guard stripped != url.path else { return nil }
            url = URL(fileURLWithPath: stripped).standardizedFileURL
        }
    }

    /// `path` with a leading `~` resolved by the one rule a command-line
    /// project argument also follows (`UserDirectories.expandingTilde`): `~`,
    /// `~/…` and the running account's own `~name` by `home`, another
    /// account's `~name` by its password-database entry. Anything else, a
    /// `~name` with no such account included, comes back as it was.
    static func expandingTilde(_ path: String, home: String) -> String {
        UserDirectories.expandingTilde(path, home: home)
    }

    /// Whether the `file:` URL `url` names the machine its path is to be
    /// read on: no host (`file:///…`), `localhost`, or one of `names`,
    /// compared without regard to case. RFC 8089 gives the host as the
    /// machine the path is on; a path read on any other is another file.
    static func namesMachine(_ url: URL, knownAs names: Set<String>) -> Bool {
        guard let host = url.host, !host.isEmpty else { return true }
        let lowered = host.lowercased()
        return lowered == "localhost" || names.contains { $0.lowercased() == lowered }
    }

    /// This machine's own name, as `gethostname` gives it and as programs
    /// that print `file:` links here (`ls --hyperlink`) spell it. Not
    /// `ProcessInfo.hostName`, which may ask DNS.
    public static func thisMachinesNames() -> Set<String> {
        var name = [CChar](repeating: 0, count: 256)
        guard gethostname(&name, name.count - 1) == 0 else { return [] }
        let text = String(cString: name)
        return text.isEmpty ? [] : [text]
    }

    /// A name with no slash followed by only a line, or a line and a column:
    /// what a compiler prints for a file in the current directory. Nothing
    /// with `//` or a non-numeric part after the colon matches, so
    /// `https://…` and `mailto:x` never reach the filesystem as paths.
    private static func isBareFileLocation(_ value: String) -> Bool {
        value.range(of: #"^[^:/]+(:[0-9]+){1,2}$"#, options: .regularExpression) != nil
    }
}
