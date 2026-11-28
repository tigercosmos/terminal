//
//  PaneLinkTargetTests.swift
//  TerminalLinux
//

import Foundation
import Glibc
import Testing

@testable import SurfacePointer

struct PaneLinkTargetTests {
    /// Resolves against `/work` and the home `home` with only `files` on
    /// disk, recording every path that was looked up.
    private func resolve(
        _ value: String, files: Set<String> = [], home: String = "/sandbox/home"
    ) -> (target: PaneLinkTarget?, lookups: [String]) {
        var lookups: [String] = []
        let target = PaneLinkTarget(resolving: value, relativeTo: "/work", home: home) { path in
            lookups.append(path)
            return files.contains(path)
        }
        return (target, lookups)
    }

    @Test func aCompilerDiagnosticInTheCurrentDirectoryIsAFile() {
        let files: Set = ["/work/main.swift"]
        let file = PaneLinkTarget.file(URL(fileURLWithPath: "/work/main.swift"))
        #expect(resolve("main.swift:12:5", files: files).target == file)
        #expect(resolve("main.swift:12", files: files).target == file)
    }

    @Test func aFileWhoseNameEndsInALocationIsTriedLiterallyFirst() {
        let files: Set = ["/work/notes:3", "/work/notes"]
        #expect(resolve("notes:3", files: files).target == .file(URL(fileURLWithPath: "/work/notes:3")))
    }

    @Test func noSuchFileFallsBackToTheURL() {
        let resolved = resolve("main.swift:12:5")
        #expect(resolved.target == .url(URL(string: "main.swift:12:5")!))
        #expect(resolved.lookups == ["/work/main.swift:12:5", "/work/main.swift:12", "/work/main.swift"])
        #expect(resolved.target?.opensWithoutAsking == false)
    }

    @Test func clearURLsNeverTouchTheFilesystem() {
        for value in [
            "https://example.com/a", "https://example.com:443", "mailto:x", "ssh://host:22",
            "javascript:alert(1)",
        ] {
            let resolved = resolve(value, files: ["/work/https", "/work/mailto", "/work/x"])
            #expect(resolved.lookups.isEmpty, "\(value) looked up \(resolved.lookups)")
            #expect(resolved.target == .url(URL(string: value)!))
        }
    }

    @Test func pathsWithASlashStillResolve() {
        let files: Set = ["/work/src/main.swift", "/abs/file.c"]
        #expect(resolve("src/main.swift:3:1", files: files).target
            == .file(URL(fileURLWithPath: "/work/src/main.swift")))
        #expect(resolve("/abs/file.c:9", files: files).target == .file(URL(fileURLWithPath: "/abs/file.c")))
        #expect(resolve("file:///abs/file.c", files: files).target == .file(URL(fileURLWithPath: "/abs/file.c")))
    }

    /// `~` is the home the caller gives — the app's, `$HOME` — and never the
    /// password database's, which Foundation's tilde expansion reads on
    /// Linux: a link `~/notes` clicked under a throwaway `HOME` used to
    /// reveal the real home's `notes`.
    @Test func aTildeIsTheHomeGivenNotThePasswordDatabases() throws {
        let databaseHome = String(cString: try #require(getpwuid(getuid())?.pointee.pw_dir))
        let home = "/sandbox/home"
        try #require(databaseHome != home)
        let files: Set = ["\(home)/notes", "\(home)", "\(databaseHome)/notes", databaseHome]

        let notes = resolve("~/notes", files: files, home: home)
        #expect(notes.target == .file(URL(fileURLWithPath: "\(home)/notes")))
        #expect(!notes.lookups.contains { $0.hasPrefix(databaseHome) }, "looked in \(notes.lookups)")
        #expect(resolve("~", files: files, home: home).target == .file(URL(fileURLWithPath: home)))
        #expect(resolve("~/notes:12", files: files, home: home).target == .file(URL(fileURLWithPath: "\(home)/notes")))
        // Percent-encoded as a link may carry it.
        #expect(resolve("%7E/notes", files: files, home: home).target == .file(URL(fileURLWithPath: "\(home)/notes")))
    }

    /// `~name` is that account's home, which only the database knows; an
    /// account it does not know leaves the name as it is, a relative path.
    @Test func anotherAccountsTildeIsItsDatabaseHome() throws {
        let root = String(cString: try #require(getpwnam("root")?.pointee.pw_dir))
        if getuid() != 0 {
            #expect(PaneLinkTarget.expandingTilde("~root/x", home: "/sandbox/home") == "\(root)/x")
            #expect(PaneLinkTarget.expandingTilde("~root", home: "/sandbox/home") == root)
        }
        #expect(PaneLinkTarget.expandingTilde("~no-such-account-7f3/x", home: "/h") == "~no-such-account-7f3/x")
        #expect(PaneLinkTarget.expandingTilde("a/~/b", home: "/h") == "a/~/b")

        let unknown = resolve("~no-such-account-7f3/notes", files: ["/work/~no-such-account-7f3/notes"])
        #expect(unknown.target == .file(URL(fileURLWithPath: "/work/~no-such-account-7f3/notes")))
    }

    /// The rule a command-line project argument follows too
    /// (`AppPathsTests.theCommandLineTildeRuleIsTheLinks`), as a link
    /// resolves: `~me/x`, naming the account the app runs as, is the app's
    /// home — under a throwaway `HOME`, not the database's, which held the
    /// same file name here. It used to reveal the real home's file.
    @Test func theLinkTildeRuleIsTheCommandLines() throws {
        let me = try #require(getpwuid(getuid())?.pointee.pw_name.map { String(cString: $0) })
        let databaseHome = String(cString: try #require(getpwuid(getuid())?.pointee.pw_dir))
        let home = "/sandbox/home"
        try #require(databaseHome != home)
        let files: Set = ["\(home)/x", home, "\(databaseHome)/x", databaseHome, "/work/a/~/b"]

        let named = resolve("~\(me)/x", files: files, home: home)
        #expect(named.target == .file(URL(fileURLWithPath: "\(home)/x")))
        #expect(!named.lookups.contains { $0.hasPrefix(databaseHome) }, "looked in \(named.lookups)")
        #expect(resolve("~\(me)", files: files, home: home).target == .file(URL(fileURLWithPath: home)))
        #expect(resolve("~/x", files: files, home: home).target == .file(URL(fileURLWithPath: "\(home)/x")))
        #expect(resolve("~", files: files, home: home).target == .file(URL(fileURLWithPath: home)))
        // Not at the start, a `~` is part of a name.
        #expect(resolve("a/~/b", files: files, home: home).target == .file(URL(fileURLWithPath: "/work/a/~/b")))
        // An account the database does not know is a name in the directory.
        #expect(resolve("~nosuchuser-7f3/x", files: files, home: home).lookups == ["/work/~nosuchuser-7f3/x"])
        if getuid() != 0 {
            let root = String(cString: try #require(getpwnam("root")?.pointee.pw_dir))
            #expect(resolve("~root/x", files: ["\(root)/x"], home: home).target == .file(URL(fileURLWithPath: "\(root)/x")))
        }
    }

    /// cursor-P 4, codex-P 5: New Browser Tab and Pane are offered only for
    /// a web page — not an OSC 8 link's `data:` target behind `https://…`
    /// text, nor a `mailto:` that would become a web search.
    @Test func onlyAWebLinkOpensInABrowser() {
        #expect(resolve("https://example.com/a").target?.browserURL == URL(string: "https://example.com/a"))
        #expect(resolve("HTTP://example.com").target?.browserURL != nil)
        for value in [
            "data:text/html,<script>alert(1)</script>", "mailto:someone@example.invalid", "vscode://open?x",
            "javascript:alert(1)", "blob:https://a/1", "about:blank", "ssh://host:22",
        ] {
            #expect(resolve(value).target != nil && resolve(value).target?.browserURL == nil, "\(value)")
        }
        #expect(PaneLinkTarget.file(URL(fileURLWithPath: "/work/a.html")).browserURL == nil)
    }

    // MARK: - On the host, inside ssh

    /// Inside ssh a path is the host's, resolved against the remote shell's
    /// directory, and offered with no look at this machine's disk — the
    /// resolver has none to look at. A file that is only on the host was
    /// left out of the menu before, and one of the same name here offered
    /// for this machine's sake.
    @Test func aPathInsideSSHIsTheHostsAndResolvedAgainstTheRemoteShellsDirectory() {
        func host(_ value: String, _ directory: String? = "/srv/app") -> PaneLinkTarget? {
            PaneLinkTarget(resolvingOnHost: value, relativeTo: directory)
        }
        #expect(host("/etc/hosts") == .hostFile("/etc/hosts"))
        #expect(host("only-there.txt") == .hostFile("/srv/app/only-there.txt"))
        #expect(host("./src/main.c:12:5") == .hostFile("/srv/app/src/main.c"))
        #expect(host("src/main.c:12") == .hostFile("/srv/app/src/main.c"))
        #expect(host("main.swift:12:5") == .hostFile("/srv/app/main.swift"))
        #expect(host("../lib/x.h") == .hostFile("/srv/lib/x.h"))
        #expect(host("/a/./b//c/../d") == .hostFile("/a/b/d"))
        #expect(host("file:///var/log/a%20b.log") == .hostFile("/var/log/a b.log"))
        #expect(host("%2Fsrv%2Fx") == .hostFile("/srv/x"))
        // Where the remote shell is is not known: only what needs no
        // directory — an absolute path, the home — is a file.
        #expect(host("only-there.txt", nil) == nil)
        #expect(host("main.swift:12", nil) == nil)
        #expect(host("/etc/hosts", nil) == .hostFile("/etc/hosts"))
        #expect(host("only-there.txt", "relative/dir") == nil)
        // `~` is the host's home, which only the host can name; another
        // account's `~name` is the host's database's, and is not guessed.
        #expect(host("~/notes", nil) == .hostFile("~/notes"))
        #expect(host("~", nil) == .hostFile("~"))
        #expect(host("%7E/notes:4", nil) == .hostFile("~/notes"))
        #expect(host("~root/x") == nil)
        // URLs are URLs on any machine.
        #expect(host("https://example.com/a") == .url(URL(string: "https://example.com/a")!))
        #expect(host("mailto:x") == .url(URL(string: "mailto:x")!))
        #expect(host("https://example.com/a")?.browserURL != nil)
        #expect(host("/etc/hosts")?.browserURL == nil && host("/etc/hosts")?.opensWithoutAsking == false)
    }

    /// review9 codex-T 2: a `file:` URL's host names the machine its path is
    /// on. Only one naming the pane's own machine — none, `localhost`, or a
    /// name the app knows it by — is a file there; `file://other-host/…`
    /// used to be offered as the same path on this machine, or inside ssh
    /// on the ssh host, a different file than the link named. Ctrl-click and
    /// the context menu both resolve through these two initializers.
    @Test func aFileURLNamingAnotherMachineIsNoFile() throws {
        let files: Set = ["/etc/config", "/abs/file.c"]
        func local(_ value: String) -> (target: PaneLinkTarget?, lookups: [String]) {
            var lookups: [String] = []
            let target = PaneLinkTarget(resolving: value, relativeTo: "/work", home: "/h", hostNames: ["here"]) {
                lookups.append($0)
                return files.contains($0)
            }
            return (target, lookups)
        }
        let other = local("file://other-host.invalid/etc/config")
        #expect(other.target == nil && other.lookups.isEmpty, "\(String(describing: other.target)) \(other.lookups)")
        #expect(local("file://other-host.invalid/abs/file.c:3").target == nil)
        #expect(local("file:///etc/config").target == .file(URL(fileURLWithPath: "/etc/config")))
        #expect(local("file://localhost/etc/config").target == .file(URL(fileURLWithPath: "/etc/config")))
        #expect(local("file://LOCALHOST/etc/config").target == .file(URL(fileURLWithPath: "/etc/config")))
        #expect(local("file://here/etc/config").target == .file(URL(fileURLWithPath: "/etc/config")))
        #expect(local("file://HERE/abs/file.c:3").target == .file(URL(fileURLWithPath: "/abs/file.c")))
        // By default this machine's own name, as `ls --hyperlink` prints it.
        let name = try #require(PaneLinkTarget.thisMachinesNames().first)
        #expect(name != "other-host.invalid")
        #expect(resolve("file://\(name)/abs/file.c", files: files).target == .file(URL(fileURLWithPath: "/abs/file.c")))
        #expect(resolve("file://other-host.invalid/abs/file.c", files: files).target == nil)

        // Inside ssh: the host's own, by no name, `localhost` or the name
        // the user's ssh gave it; anything else — this machine's name
        // included — is refused rather than taken for the host.
        func onHost(_ value: String) -> PaneLinkTarget? {
            PaneLinkTarget(resolvingOnHost: value, relativeTo: "/srv/app", hostNames: ["build"])
        }
        #expect(onHost("file://other-host.invalid/etc/config") == nil)
        #expect(onHost("file://\(name)/etc/config") == nil || name.lowercased() == "build")
        #expect(onHost("file:///etc/config") == .hostFile("/etc/config"))
        #expect(onHost("file://localhost/etc/config") == .hostFile("/etc/config"))
        #expect(onHost("file://build/etc/config:7") == .hostFile("/etc/config"))
        #expect(onHost("file://BUILD/etc/config") == .hostFile("/etc/config"))
        #expect(PaneLinkTarget(resolvingOnHost: "file://build/etc/config", relativeTo: nil) == nil,
                "with no name known for the host, only no host or localhost is it")
    }

    /// A host file's `~` once the host has named its home, and every path
    /// made normal by name alone.
    @Test func aHostPathTakesTheHostsHome() {
        #expect(PaneLinkTarget.hostPath("~", home: "/home/u") == "/home/u")
        #expect(PaneLinkTarget.hostPath("~/notes", home: "/home/u") == "/home/u/notes")
        #expect(PaneLinkTarget.hostPath("~/a/../b", home: "/home/u/") == "/home/u/b")
        #expect(PaneLinkTarget.hostPath("~/../../../x", home: "/home/u") == "/x")
        #expect(PaneLinkTarget.hostPath("/a/b", home: "/ignored") == "/a/b")
        #expect(PaneLinkTarget.hostPath("~/x", home: ".") == nil, "a home the host could not name")
        #expect(PaneLinkTarget.hostPath("relative", home: "/home/u") == nil)
        #expect(PaneLinkTarget.hostPath("~other/x", home: "/home/u") == nil)
    }

    /// codex-P 4: a web link longer than a browser holds is not offered for
    /// one — the browser would open empty — while one at the bound is.
    @Test func aWebLinkTooLongForABrowserIsNotOffered() {
        let start = "https://example.com/#"
        let atBound = start + String(repeating: "x", count: PaneLinkTarget.maximumBrowserAddressBytes - start.utf8.count)
        #expect(resolve(atBound).target?.browserURL?.absoluteString == atBound)
        let past = atBound + "x"
        #expect(resolve(past).target != nil && resolve(past).target?.browserURL == nil)
    }
}
