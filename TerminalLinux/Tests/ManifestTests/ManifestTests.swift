//
//  ManifestTests.swift
//  TerminalLinux
//

import Foundation
import Testing

/// The package manifest says what each module uses, and the sources say it
/// again in their `import` lines; these keep the two the same. A dependency
/// nobody imports makes a module look coupled to a piece it never touches
/// (`ShellPalette` declared `ShellInterfaces`), and an import nobody
/// declares compiles only for as long as another dependency happens to drag
/// the module in (`AlacrittyHostTests` imported `CTerminalAlacritty`), which
/// a change of build system or of that other dependency ends with a
/// "missing required module".
///
/// Both are read as text, with no build: the manifest's targets and their
/// dependency lists, and every Swift file's `import` lines, `#if` branches
/// included.
struct ManifestTests {
    /// …/TerminalLinux/Tests/ManifestTests/this file.
    static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func manifest() throws -> Manifest {
        try Manifest(text: String(contentsOf: packageRoot.appendingPathComponent("Package.swift"), encoding: .utf8))
    }

    // MARK: - Declared is imported

    /// Dependencies that are rightly declared without a Swift `import`, each
    /// for the reason given. Asked of every declared dependency nobody
    /// imports; anything else is a mismatch.
    static func isDeclaredWithoutImport(
        _ dependency: String, by target: Manifest.Target, in manifest: Manifest, imports: Set<String>
    ) -> Bool {
        switch dependency {
        // Flags only: GtkSourceView's and WebKitGTK's compiler flags, which
        // `CGtk`'s umbrella header needs wherever the header is read — in
        // every module that sees `CGtk`, directly or through another.
        case "CGtkSourceFlags", "CWebKitFlags":
            return manifest.closure(of: target).contains("CGtk")
        // TerminalCore's interface names OpenCombine's types, so a module
        // that sees TerminalCore compiles against OpenCombine's module too.
        case "OpenCombine":
            return manifest.closure(of: target).contains("TerminalCore")
        // The archive's linker settings live on `AlacrittyHost`: a module
        // that calls the bridge through `CTerminalAlacritty` links it.
        case "AlacrittyHost":
            return imports.contains("CTerminalAlacritty")
        default:
            // An executable a test target runs, built for it, not imported.
            return target.kind == .testTarget && manifest.target(named: dependency)?.kind == .executableTarget
        }
    }

    @Test func eachTargetDeclaresWhatItImportsAndNothingElse() throws {
        let manifest = try Self.manifest()
        var mismatches: [String] = []
        var checked = 0
        for target in manifest.targets where target.kind != .systemLibrary {
            let sources = Self.packageRoot.appendingPathComponent(target.path)
            guard let imports = try Self.imports(under: sources) else { continue }
            checked += 1
            let known = imports.intersection(manifest.moduleNames)
            let declared = Set(target.dependencies.map(Manifest.moduleName))
            for missing in known.subtracting(declared).sorted() {
                mismatches.append("\(target.name) imports \(missing) but does not declare it")
            }
            for dependency in target.dependencies.sorted()
            where !known.contains(Manifest.moduleName(dependency))
                && !Self.isDeclaredWithoutImport(dependency, by: target, in: manifest, imports: imports) {
                mismatches.append("\(target.name) declares \(dependency) but imports it nowhere")
            }
        }
        #expect(checked > 60, "checked only \(checked) targets")
        #expect(mismatches.isEmpty, "Package.swift and the imports disagree:\n\(mismatches.joined(separator: "\n"))")
    }

    // MARK: - Where pieces meet

    /// What every piece may import: the layers below the pieces.
    static let sharedModules: Set<String> = [
        "TerminalCore", "TerminalCoreFixtures", "OpenCombine",
        "CTerminalAlacritty", "CGLibMainLoop", "CGtk", "CGtkSourceFlags", "CWebKitFlags", "CGtkSupport",
        "CProcessHandle",
        "TerminalSurface", "AlacrittyHost", "GLibMainQueue", "GtkInterop", "TerminalResources",
        "HeldProcesses", "FileIconTable", "FileIconsGtk", "GhosttyTheme", "WorkspaceModel", "ShellInterfaces",
    ]

    /// Where one piece builds on another — the composition points, each with
    /// what it may import beyond `sharedModules`. Keep in step with the
    /// manifest's comment on the rule.
    static let compositionPoints: [String: Set<String>] = [
        // The pane assembles its renderer and input pieces.
        "TerminalPane": ["SurfaceCells", "SurfaceKeys", "SurfacePointer", "PaneGlyphs", "PaneGLRenderer"],
        // Its pointer and clipboard handling attach to a pane.
        "PanePointerGtk": ["TerminalPane", "SurfaceKeys", "SurfacePointer"],
        "PaneClipboardGtk": ["TerminalPane", "SurfaceKeys", "SurfacePointer"],
        // The shell's seams carry a pane's appearance.
        "ShellInterfaces": ["TerminalPane", "PaneGlyphs"],
        // A session is a pane with its attachments.
        "ShellSessions": ["TerminalPane", "PanePointerGtk", "PaneClipboardGtk", "PaneGlyphs", "SurfacePointer"],
        // The preferences preview a pane's font and palette.
        "ShellSettings": ["TerminalPane", "PaneGlyphs"],
        // The four panels implement the panel contract.
        "PanelFiles": ["ShellPanels"], "PanelGit": ["ShellPanels"],
        "PanelCompare": ["ShellPanels"], "PanelInfo": ["ShellPanels"],
        // Automation reports and drives agents.
        "AutomationService": ["AgentModel"],
    ]

    /// The app, the command, the checks and the tests join pieces freely:
    /// that is what they are for. So do the app's host library, which both
    /// the app and its checks run, and the tests' shared support.
    static let compositionLibraries: Set<String> = ["TerminalApp", "TestScratch", "GtkTestSupport", "WorkspaceFakes"]

    static func isCompositionRoot(_ target: Manifest.Target) -> Bool {
        target.kind == .executableTarget || target.kind == .testTarget || compositionLibraries.contains(target.name)
    }

    /// The app's executable is only its entry point: it reaches the pieces
    /// through the host library, never by joining them itself, and never
    /// links the checks, which are a program of their own.
    @Test func theAppIsTheHostAndNoCheck() throws {
        let manifest = try Self.manifest()
        let app = try #require(manifest.target(named: "terminal-linux"))
        let check = try #require(manifest.target(named: "terminal-linux-check"))
        let host = try #require(manifest.target(named: "TerminalApp"))
        #expect(app.kind == .executableTarget && check.kind == .executableTarget && host.kind == .target)
        #expect(app.dependencies.contains("TerminalApp") && check.dependencies.contains("TerminalApp"))
        #expect(!manifest.closure(of: app).contains("terminal-linux-check"))
        #expect(!manifest.closure(of: host).contains("terminal-linux-check"))
        // Nor what the checks share: their display guard and input injector
        // are no part of the app.
        #expect(!manifest.closure(of: app).contains("CheckSupport") && !manifest.closure(of: host).contains("CheckSupport"))
        // Nor the input method the checks type a composition through.
        #expect(
            !manifest.closure(of: app).contains("CCheckInputMethod")
                && !manifest.closure(of: host).contains("CCheckInputMethod")
        )
        // A piece the app would join itself is the host's to join.
        let pieces = Set(manifest.targets.filter { $0.kind == .target }.map(\.name))
            .subtracting(Self.sharedModules).subtracting(Self.compositionLibraries)
        #expect(app.dependencies.intersection(pieces).isEmpty, "terminal-linux joins \(app.dependencies.intersection(pieces).sorted())")
        let sources = try FileManager.default.contentsOfDirectory(
            atPath: Self.packageRoot.appendingPathComponent(app.path).path
        )
        #expect(sources == ["main.swift"], "terminal-linux holds more than its entry point: \(sources.sorted())")
    }

    // MARK: - What the gates run

    /// `make test-linux` and `make test-linux-display` run each directory
    /// under `Tests` whose name ends in `Tests`, by that name, as a test
    /// target (the Makefile's `LINUX_TEST_TARGETS` wildcard). They must be
    /// the manifest's test targets exactly: a target renamed in the manifest
    /// but not on disk would "pass" under its old name having run nothing,
    /// and the new one would never run.
    @Test func theGatesRunEveryTestTargetByItsName() throws {
        let makefile = try String(
            contentsOf: Self.packageRoot.deletingLastPathComponent().appendingPathComponent("Makefile"), encoding: .utf8
        )
        #expect(makefile.contains("\nLINUX_TEST_TARGETS = $(notdir $(wildcard $(LINUX)/Tests/*Tests))\n"),
                "the Makefile no longer finds the test targets the way this test reads them")
        let tests = Self.packageRoot.appendingPathComponent("Tests")
        let directories = Set(try FileManager.default.contentsOfDirectory(atPath: tests.path).filter { name in
            var isDirectory: ObjCBool = false
            return name.hasSuffix("Tests")
                && FileManager.default.fileExists(atPath: tests.appendingPathComponent(name).path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        })
        let manifest = try Self.manifest()
        let testTargets = manifest.targets.filter { $0.kind == .testTarget }
        let declared = Set(testTargets.map(\.name))
        #expect(directories == declared,
                "run by the gates but no test target: \(directories.subtracting(declared).sorted()); never run: \(declared.subtracting(directories).sorted())")
        #expect(testTargets.allSatisfy { $0.path == "Tests/\($0.name)" },
                "a test target outside Tests/<its name>: \(testTargets.filter { $0.path != "Tests/\($0.name)" }.map(\.name))")
    }

    @Test func piecesMeetOnlyAtTheCompositionPoints() throws {
        let manifest = try Self.manifest()
        var crossings: [String] = []
        for target in manifest.targets where target.kind != .systemLibrary && !Self.isCompositionRoot(target) {
            guard let imports = try Self.imports(under: Self.packageRoot.appendingPathComponent(target.path))
            else { continue }
            let allowed = Self.sharedModules.union(Self.compositionPoints[target.name] ?? [])
            for piece in imports.intersection(manifest.moduleNames).subtracting(allowed).sorted() {
                crossings.append("\(target.name) imports the piece \(piece)")
            }
        }
        #expect(crossings.isEmpty, "a new composition point belongs in the list, and the manifest's comment:\n\(crossings.joined(separator: "\n"))")
        // A point that no longer composes anything is stale.
        for (point, pieces) in Self.compositionPoints {
            let target = try #require(manifest.target(named: point), "\(point) is not a target any more")
            let imports = try #require(try Self.imports(under: Self.packageRoot.appendingPathComponent(target.path)))
            #expect(!imports.isDisjoint(with: pieces), "\(point) composes none of \(pieces.sorted()): drop it")
        }
    }

    // MARK: - The reader itself

    /// The readers have to see what they are meant to, or the tests above
    /// prove nothing.
    @Test func theReadersFindDependenciesAndImports() throws {
        let manifest = try Manifest(text: """
            let combineDependencies: [Target.Dependency] = []
            let package = Package(
                name: "Sample",
                dependencies: [.package(path: "../TerminalCore")],
                targets: [
                    .systemLibrary(name: "CThing", pkgConfig: "thing"),
                    // "Commented": a name in a comment is not a dependency.
                    .target(name: "Thing", dependencies: ["CThing"]),
                    .target(
                        name: "user-of-thing",
                        dependencies: [
                            "Thing", // "NotThis"
                            .product(name: "TerminalCore", package: "TerminalCore"),
                        ] + combineDependencies,
                        path: "Elsewhere/User"
                    ),
                    .testTarget(name: "ThingTests", dependencies: ["Thing", "user-of-thing"]),
                ]
            )
            """)
        #expect(manifest.targets.map(\.name) == ["CThing", "Thing", "user-of-thing", "ThingTests"])
        let user = try #require(manifest.target(named: "user-of-thing"))
        #expect(user.dependencies == ["Thing", "TerminalCore", "OpenCombine"])
        #expect(user.path == "Elsewhere/User" && user.kind == .target)
        #expect(manifest.target(named: "ThingTests")?.path == "Tests/ThingTests")
        #expect(manifest.closure(of: user).isSuperset(of: ["Thing", "CThing", "TerminalCore", "OpenCombine"]))
        #expect(Manifest.moduleName("user-of-thing") == "user_of_thing")

        #expect(Self.imports(in: """
            import Foundation
            @testable import user_of_thing
            #if canImport(Combine)
            import Combine
            #else
            import OpenCombine
            #endif
            // import Commented
            import struct TerminalCore.PanelRoot
              @preconcurrency import Indented
            let text = "import NotAnImport"
            """) == ["Foundation", "user_of_thing", "Combine", "OpenCombine", "TerminalCore", "Indented"])
        let quotes = String(repeating: "\"", count: 3)
        #expect(Self.imports(in: "import Real\nlet sample = \(quotes)\n    import InALiteral\n    \(quotes)\n")
            == ["Real"])
    }

    /// The modules the Swift files under `directory` import, or nil for a
    /// directory with none — a C target, whose dependencies are its headers'.
    static func imports(under directory: URL) throws -> Set<String>? {
        guard let files = FileManager.default.enumerator(atPath: directory.resolvingSymlinksInPath().path) else {
            return nil
        }
        var imports: Set<String> = []
        var swiftFiles = 0
        for case let file as String in files where file.hasSuffix(".swift") {
            swiftFiles += 1
            imports.formUnion(Self.imports(in: try String(
                contentsOf: directory.resolvingSymlinksInPath().appendingPathComponent(file), encoding: .utf8
            )))
        }
        return swiftFiles == 0 ? nil : imports
    }

    /// The modules `text` imports: each line that is an `import`, with its
    /// attributes and any declaration kind (`import struct M.T`) read past.
    /// A line inside a `"""` literal is text, not an import.
    static func imports(in text: String) -> Set<String> {
        let kinds: Set<String> = ["struct", "class", "enum", "protocol", "typealias", "func", "var", "let"]
        var modules: Set<String> = []
        var inLiteral = false
        for line in text.split(separator: "\n") {
            if line.components(separatedBy: "\"\"\"").count % 2 == 0 {
                inLiteral.toggle()
                continue
            }
            if inLiteral { continue }
            var words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })[...]
            while let first = words.first, first.hasPrefix("@") { words = words.dropFirst() }
            guard words.first == "import", words.count >= 2 else { continue }
            words = words.dropFirst()
            if let kind = words.first, kinds.contains(String(kind)) { words = words.dropFirst() }
            guard let path = words.first, let module = path.split(separator: ".").first else { continue }
            modules.insert(String(module))
        }
        return modules
    }
}

/// `Package.swift`'s targets, as text: each `.target`, `.testTarget`,
/// `.executableTarget` and `.systemLibrary`, its name, its sources' path and
/// the names in its `dependencies` list — a target's by name, a product's by
/// its name, and `combineDependencies` as `OpenCombine`.
struct Manifest {
    enum Kind: String {
        case target, testTarget, executableTarget, systemLibrary
    }

    struct Target {
        let name: String
        let kind: Kind
        let path: String
        let dependencies: Set<String>
    }

    let targets: [Target]

    /// What the other package gives, by product, and what each brings with it.
    static let products: [String: Set<String>] = [
        "TerminalCore": ["OpenCombine"], "TerminalCoreFixtures": ["TerminalCore", "OpenCombine"], "OpenCombine": [],
    ]

    init(text: String) throws {
        let code = Array(Self.removingComments(text))
        var targets: [Target] = []
        var index = 0
        while index < code.count {
            guard code[index] == ".", let (kind, open) = Self.kind(at: index, in: code) else {
                index += 1
                continue
            }
            let close = try Self.matching(open, in: code)
            let body = String(code[(open + 1)..<close])
            guard let name = Self.string(after: "name:", in: body) else {
                throw ManifestError("a target without a name at offset \(index)")
            }
            let path = Self.string(after: "path:", in: body)
                ?? (kind == .testTarget ? "Tests/\(name)" : "Sources/\(name)")
            targets.append(Target(name: name, kind: kind, path: path, dependencies: try Self.dependencies(in: body)))
            index = close
        }
        self.targets = targets
    }

    func target(named name: String) -> Target? { targets.first { $0.name == name } }

    /// Every module name an `import` could name: the targets' and the products'.
    var moduleNames: Set<String> { Set(targets.map { Self.moduleName($0.name) }).union(Self.products.keys) }

    /// What `target` sees: its dependencies and theirs, all the way down.
    func closure(of target: Target) -> Set<String> {
        var seen: Set<String> = []
        var pending = Array(target.dependencies)
        while let next = pending.popLast() {
            guard seen.insert(next).inserted else { continue }
            pending += self.target(named: next).map { Array($0.dependencies) } ?? Array(Self.products[next] ?? [])
        }
        return seen
    }

    /// The module a target compiles to: its name with what an identifier
    /// cannot hold made `_`, as SwiftPM does.
    static func moduleName(_ target: String) -> String {
        String(target.map { $0.isLetter || $0.isNumber || $0 == "_" ? $0 : "_" })
    }

    private static func kind(at index: Int, in code: [Character]) -> (Kind, Int)? {
        for kind in [Kind.target, .testTarget, .executableTarget, .systemLibrary] {
            let word = Array(".\(kind.rawValue)(")
            if index + word.count <= code.count, Array(code[index..<(index + word.count)]) == word {
                return (kind, index + word.count - 1)
            }
        }
        return nil
    }

    /// The index of the bracket closing the one at `open`, strings skipped.
    private static func matching(_ open: Int, in code: [Character]) throws -> Int {
        let pairs: [Character: Character] = ["(": ")", "[": "]"]
        var stack: [Character] = []
        var inString = false
        for index in open..<code.count {
            let character = code[index]
            if character == "\"" { inString.toggle() }
            if inString { continue }
            if let closing = pairs[character] {
                stack.append(closing)
            } else if character == stack.last {
                stack.removeLast()
                if stack.isEmpty { return index }
            }
        }
        throw ManifestError("unbalanced brackets from offset \(open)")
    }

    /// The string literal after `label` at the top level of `body`.
    private static func string(after label: String, in body: String) -> String? {
        var depth = 0
        var inString = false
        let characters = Array(body)
        let word = Array(label)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "\"" { inString.toggle() }
            if !inString {
                if "([".contains(character) { depth += 1 }
                if ")]".contains(character) { depth -= 1 }
                if depth == 0, index + word.count <= characters.count,
                   Array(characters[index..<(index + word.count)]) == word,
                   index == 0 || !(characters[index - 1].isLetter) {
                    let rest = String(characters[(index + word.count)...]).drop { $0 == " " || $0 == "\n" }
                    guard rest.first == "\"" else { return nil }
                    return String(rest.dropFirst().prefix { $0 != "\"" })
                }
            }
            index += 1
        }
        return nil
    }

    /// The names in `body`'s `dependencies: [...]`, and `OpenCombine` when
    /// `combineDependencies` is added to it.
    private static func dependencies(in body: String) throws -> Set<String> {
        let code = Array(body)
        let label = Array("dependencies:")
        guard let start = (0...(max(code.count - label.count, 0))).first(where: {
            $0 + label.count <= code.count && Array(code[$0..<($0 + label.count)]) == label
        }), let open = code[(start + label.count)...].firstIndex(of: "[") else { return [] }
        let close = try matching(open, in: code)
        var list = String(code[(open + 1)..<close])
        var names: Set<String> = []
        // A product by its name; its package is not a dependency name.
        while let product = list.range(of: ".product(") {
            let tail = list[product.upperBound...]
            guard let end = tail.firstIndex(of: ")") else { break }
            if let name = string(after: "name:", in: String(tail[..<end])) { names.insert(name) }
            list.removeSubrange(product.lowerBound...end)
        }
        var inString = false
        var current = ""
        for character in list {
            if character == "\"" {
                if inString { names.insert(current) }
                inString.toggle()
                current = ""
            } else if inString {
                current.append(character)
            }
        }
        let after = String(code[(close + 1)...]).drop { $0 == " " || $0 == "\n" }
        if after.hasPrefix("+") && after.dropFirst().drop(while: { $0 == " " }).hasPrefix("combineDependencies") {
            names.insert("OpenCombine")
        }
        return names
    }

    /// `text` without its `//` comments, a `//` inside a string kept.
    private static func removingComments(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
            var inString = false
            var previous: Character = " "
            for index in line.indices {
                let character = line[index]
                if character == "\"" { inString.toggle() }
                if !inString, character == "/", previous == "/" {
                    return line[..<line.index(before: index)]
                }
                previous = character
            }
            return line
        }.joined(separator: "\n")
    }
}

struct ManifestError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
