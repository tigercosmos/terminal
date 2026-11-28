//
//  ShaderCacheTests.swift
//  TerminalLinux
//

import Foundation
import Testing

/// Every program here that makes a GL context, and the unit tests as `make
/// test-linux` runs them, turn Mesa's shader cache off before GTK starts.
/// Mesa keeps that cache under `$XDG_CACHE_HOME`, or else under the home the
/// password database names — not `$HOME` — so a check run under a throwaway
/// `HOME` still wrote the user's real `~/.cache/mesa_shader_cache`.
struct ShaderCacheTests {
    static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    static func source(_ path: String) throws -> String {
        try String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8)
    }

    /// Whether `text` sets the variable in code, not only in a comment.
    static func setsVariable(_ text: String) -> Bool {
        text.components(separatedBy: "\n").contains { line in
            let code = line.trimmingCharacters(in: .whitespaces)
            return !code.hasPrefix("//") && code.contains("MESA_SHADER_CACHE_DISABLE")
                && (code.contains("setenv(") || code.contains("= \"true\"") || code.contains("=true"))
        }
    }

    /// Each check program turns it off first thing: through the checks'
    /// shared `CheckEnvironment.dropShaderCache()`, or by setting the
    /// variable itself, before GTK, GLib's main queue or the app's host
    /// starts.
    @Test(arguments: [
        "pane-gl-renderer-check", "pane-pointer-check", "pane-clipboard-check", "shell-sessions-check",
        "terminal-linux-check",
    ])
    func eachCheckTurnsTheCacheOffAtStartup(program: String) throws {
        let main = try Self.source("TerminalLinux/Sources/\(program)/main.swift")
        let lines = main.components(separatedBy: "\n")
        let code = { (line: String) in !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        let turnedOff = try #require(
            lines.firstIndex { code($0) && $0.contains("CheckEnvironment.dropShaderCache()") }
                ?? lines.firstIndex { Self.setsVariable($0) },
            "\(program)/main.swift leaves Mesa's shader cache on"
        )
        let starts = ["gtk_init(", "gtk_application_new(", "adw_application_new(", "GLibMainQueue.install(", "AppHost.prepareToRun("]
        let firstStart = lines.firstIndex { line in code(line) && starts.contains { line.contains($0) } }
        #expect(firstStart.map { turnedOff < $0 } ?? true, "\(program) turns it off only after something started")
    }

    /// The checks' shared switch, and the app's own check: `terminal-linux-check`,
    /// a program of its own; the app itself, which a user runs, keeps the
    /// user's cache.
    @Test func theAppsChecksTurnItOffBeforeAnythingStarts() throws {
        let environment = try Self.source("TerminalLinux/Sources/CheckSupport/CheckEnvironment.swift")
        #expect(environment.contains("static let shaderCacheVariable = \"MESA_SHADER_CACHE_DISABLE\""))
        #expect(environment.contains("setenv(shaderCacheVariable, \"true\", 1)"))
        let main = try Self.source("TerminalLinux/Sources/terminal-linux-check/main.swift")
        let call = try #require(main.range(of: "CheckEnvironment.dropShaderCache()"), "terminal-linux-check never calls it")
        let preparation = try #require(main.range(of: "AppHost.prepareToRun()"))
        let application = try #require(main.range(of: "adw_application_new"))
        #expect(call.lowerBound < preparation.lowerBound && call.lowerBound < application.lowerBound,
                "turned off only after the host or the application starts")
    }

    /// `make test-linux` (and every display target) runs the tests through
    /// scripts/test-linux-display.sh, which turns the cache off in its first
    /// stage, before it starts an X server, a bus or a test.
    @Test func makeTestLinuxRunsTheTestsWithoutIt() throws {
        let makefile = try Self.source("Makefile")
        let recipe = try #require(
            makefile.components(separatedBy: "\ntest-linux:").dropFirst().first?.components(separatedBy: "\n\n").first
        )
        #expect(recipe.contains("LINUX_CHECK_MODE=headless $(LINUX_DISPLAY_RUN)"), "test-linux: \(recipe)")
        #expect(makefile.contains("\nLINUX_DISPLAY_RUN = sh scripts/test-linux-display.sh\n"))
        let script = try Self.source("scripts/test-linux-display.sh")
        let setting = try #require(script.range(of: "export LIBGL_ALWAYS_SOFTWARE=1 MESA_SHADER_CACHE_DISABLE=true"))
        let firstStart = try #require(script.range(of: "exec sh \"$0\""))
        #expect(setting.lowerBound < firstStart.lowerBound, "turned off only after something started")
    }
}
