//
//  KeroAgentIntegrations.swift
//  TerminalCore
//

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// Native lifecycle integrations for agent CLIs whose public event surfaces
/// cover an interactive turn. Terminal never infers lifecycle state from rendered
/// terminal text, so these events are the only source of blocked and completed
/// transitions. Managed integrations are links into the app bundle so a Terminal
/// update cannot leave copied hook/plugin code stale.
public nonisolated enum KeroAgentIntegrations {
    public enum Kind: String, CaseIterable, Sendable {
        case pi
        case opencode
        case grok
        /// A Claude Code plugin whose manifest carries its hooks inline, so
        /// the single linked file is the whole plugin. Claude Code loads a
        /// plugin folder found in its skills directory without a marketplace
        /// or an edit to the user's `settings.json`.
        case claude

        var marker: String { "TERMINAL_INTEGRATION_ID=\(rawValue)" }

        var resource: (name: String, extension: String, directories: [String?]) {
            switch self {
            case .pi:
                return (
                    "terminal-agent-state.pi", "txt",
                    ["AgentIntegrations/pi", "pi", nil]
                )
            case .opencode:
                return (
                    "terminal-agent-state", "js",
                    ["AgentIntegrations/opencode", "opencode", nil]
                )
            case .grok:
                return (
                    "terminal-agent-state.grok", "json",
                    ["AgentIntegrations/grok", "grok", nil]
                )
            case .claude:
                return (
                    "terminal-agent-state.claude", "json",
                    ["AgentIntegrations/claude", "claude", nil]
                )
            }
        }

        var resourceFileName: String {
            let resource = resource
            return "\(resource.name).\(resource.extension)"
        }

        func installationRoot(
            homeURL: URL,
            environment: [String: String]
        ) -> URL {
            switch self {
            case .pi:
                if let configured = environment["PI_CODING_AGENT_DIR"],
                   !configured.isEmpty {
                    return expandedURL(configured, homeURL: homeURL)
                }
                return homeURL.appendingPathComponent(".pi/agent", isDirectory: true)
            case .opencode:
                return homeURL.appendingPathComponent(
                    ".config/opencode",
                    isDirectory: true
                )
            case .grok:
                if let configured = environment["GROK_HOME"],
                   !configured.isEmpty {
                    return expandedURL(configured, homeURL: homeURL)
                }
                return homeURL.appendingPathComponent(".grok", isDirectory: true)
            case .claude:
                if let configured = environment["CLAUDE_CONFIG_DIR"],
                   !configured.isEmpty {
                    return expandedURL(configured, homeURL: homeURL)
                }
                return homeURL.appendingPathComponent(".claude", isDirectory: true)
            }
        }

        func destinationURL(
            homeURL: URL,
            environment: [String: String]
        ) -> URL {
            let root = installationRoot(homeURL: homeURL, environment: environment)
            switch self {
            case .pi:
                return root.appendingPathComponent(
                    "extensions/terminal-agent-state.ts",
                    isDirectory: false
                )
            case .opencode:
                return root.appendingPathComponent(
                    "plugins/terminal-agent-state.js",
                    isDirectory: false
                )
            case .grok:
                return root.appendingPathComponent(
                    "hooks/terminal-agent-state.json",
                    isDirectory: false
                )
            case .claude:
                return root.appendingPathComponent(
                    "skills/terminal-agent-state/.claude-plugin/plugin.json",
                    isDirectory: false
                )
            }
        }

        /// Folders the install creates only to hold the link, innermost
        /// first. Removing the link leaves them empty, and an empty folder in
        /// Claude Code's skills directory still reads as a broken plugin.
        func linkOnlyDirectories(homeURL: URL, environment: [String: String]) -> [URL] {
            switch self {
            case .claude:
                let plugin = destinationURL(homeURL: homeURL, environment: environment)
                    .deletingLastPathComponent()
                return [plugin, plugin.deletingLastPathComponent()]
            case .pi, .opencode, .grok:
                return []
            }
        }
    }

    public enum IntegrationError: Error, LocalizedError {
        case message(String)

        public var errorDescription: String? {
            switch self {
            case .message(let message): message
            }
        }
    }

    /// Validates every integration whose agent config already exists. Missing
    /// agents are intentionally skipped so turning the agents setting on never
    /// creates unrelated provider configuration in the user's home directory.
    public static func preflightInstallAvailable(
        bundle: Bundle = .main,
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        for kind in Kind.allCases {
            let root = kind.installationRoot(homeURL: homeURL, environment: environment)
            guard isDirectory(root) else { continue }
            let source = try source(for: kind, bundle: bundle)
            let destination = kind.destinationURL(
                homeURL: homeURL,
                environment: environment
            )
            if itemType(at: destination) != nil,
               !isManaged(destination, kind: kind, sourceURL: source.url) {
                throw IntegrationError.message(
                    "The \(kind.rawValue) integration at \(destination.path) is not managed by Terminal."
                )
            }
            // A folder of the plugin's name that holds anything else is the
            // user's own skill or plugin; the link must not be planted in it.
            let path = [destination] + kind.linkOnlyDirectories(homeURL: homeURL, environment: environment)
            for (folder, expected) in zip(path.dropFirst(), path) where itemType(at: folder) != nil {
                let entries = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [""]
                guard itemType(at: folder) == .typeDirectory,
                      // Finder drops `.DS_Store` into any folder it shows.
                      entries.allSatisfy({ $0 == expected.lastPathComponent || $0 == ".DS_Store" })
                else {
                    throw IntegrationError.message(
                        "\(folder.path) is not managed by Terminal, so its \(kind.rawValue) integration was not added there."
                    )
                }
            }
        }
    }

    public static func installAvailable(
        bundle: Bundle = .main,
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        try preflightInstallAvailable(
            bundle: bundle,
            homeURL: homeURL,
            environment: environment
        )
        for kind in Kind.allCases {
            let root = kind.installationRoot(homeURL: homeURL, environment: environment)
            guard isDirectory(root) else { continue }
            let source = try source(for: kind, bundle: bundle)
            let destination = kind.destinationURL(
                homeURL: homeURL,
                environment: environment
            )
            if isCurrentLink(destination, sourceURL: source.url) { continue }
            // Recheck ownership after the all-destination preflight so a file
            // changed concurrently is never replaced.
            if itemType(at: destination) != nil,
               !isManaged(destination, kind: kind, sourceURL: source.url) {
                throw IntegrationError.message(
                    "The \(kind.rawValue) integration at \(destination.path) changed while Terminal was installing it."
                )
            }
            try replaceWithLink(at: destination, sourceURL: source.url, kind: kind)
        }
    }

    public static func preflightUninstallManaged(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        for kind in Kind.allCases {
            let destination = kind.destinationURL(
                homeURL: homeURL,
                environment: environment
            )
            guard itemType(at: destination) != nil else { continue }
            guard isManaged(destination, kind: kind, sourceURL: nil) else {
                throw IntegrationError.message(
                    "The \(kind.rawValue) integration at \(destination.path) has local changes."
                )
            }
        }
    }

    public static func uninstallManaged(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        try preflightUninstallManaged(homeURL: homeURL, environment: environment)
        for kind in Kind.allCases {
            let destination = kind.destinationURL(
                homeURL: homeURL,
                environment: environment
            )
            guard itemType(at: destination) != nil else { continue }
            try removeManaged(at: destination, kind: kind)
            // Only once Terminal's own link is gone: an empty folder found
            // without one may be the start of something the user is making.
            for directory in kind.linkOnlyDirectories(homeURL: homeURL, environment: environment) {
                removeIfEmpty(directory)
            }
        }
    }

    /// Only an empty folder goes: anything the user put beside the link is
    /// theirs, and keeps the folder. `rmdir` refuses a folder that is not
    /// empty, so a file written there after a check is never taken with it.
    private static func removeIfEmpty(_ url: URL) {
        guard itemType(at: url) == .typeDirectory else { return }
        _ = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.rmdir($0) }
        }
    }

    private struct Source {
        let url: URL
    }

    private static func source(for kind: Kind, bundle: Bundle) throws -> Source {
        let resource = kind.resource
        for directory in resource.directories {
            guard let url = bundle.url(
                forResource: resource.name,
                withExtension: resource.extension,
                subdirectory: directory
            ) else { continue }
            let data = try Data(contentsOf: url)
            guard let text = String(data: data, encoding: .utf8),
                  text.contains(kind.marker) else { continue }
            return Source(url: url.standardizedFileURL)
        }
        throw IntegrationError.message(
            "Terminal's bundled \(kind.rawValue) lifecycle integration is missing."
        )
    }

    private static func isManaged(
        _ url: URL,
        kind: Kind,
        sourceURL: URL?
    ) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count <= 256 * 1_024,
              let text = String(data: data, encoding: .utf8)
        else {
            // A moved or replaced app can leave Terminal's absolute resource link
            // temporarily dangling. Recognize only its exact resource name
            // beneath an app bundle so launch reconciliation can repair it.
            guard itemType(at: url) == .typeSymbolicLink,
                  let target = symbolicLinkTarget(at: url),
                  target.lastPathComponent == kind.resourceFileName,
                  target.path.contains(".app/Contents/Resources/")
            else { return false }
            return true
        }
        if text.contains(kind.marker) { return true }
        guard let sourceURL else { return false }
        return isCurrentLink(url, sourceURL: sourceURL)
    }

    private static func isCurrentLink(_ url: URL, sourceURL: URL) -> Bool {
        guard itemType(at: url) == .typeSymbolicLink,
              let target = symbolicLinkTarget(at: url)
        else { return false }
        return target.standardizedFileURL.path == sourceURL.standardizedFileURL.path
    }

    private static func symbolicLinkTarget(at url: URL) -> URL? {
        guard let path = try? FileManager.default.destinationOfSymbolicLink(
            atPath: url.path
        ) else { return nil }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        return url.deletingLastPathComponent().appendingPathComponent(path)
    }

    /// The ownership checks above ran a moment ago, and the agent's own
    /// installer or the user can write here meanwhile. Removal moves the file
    /// aside and checks what was moved, so the file judged to be Terminal's is
    /// the one deleted; anything else is put back.
    static func removeManaged(at destination: URL, kind: Kind) throws {
        let fileManager = FileManager.default
        let parked = destination.deletingLastPathComponent().appendingPathComponent(
            ".\(destination.lastPathComponent).terminal-removing-\(UUID().uuidString)"
        )
        try fileManager.moveItem(at: destination, to: parked)
        guard isManaged(parked, kind: kind, sourceURL: nil) else {
            try? fileManager.moveItem(at: parked, to: destination)
            throw IntegrationError.message(
                "The \(kind.rawValue) integration at \(destination.path) changed while Terminal was removing it."
            )
        }
        try fileManager.removeItem(at: parked)
    }

    static func replaceWithLink(
        at destination: URL,
        sourceURL: URL,
        kind: Kind
    ) throws {
        let fileManager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fileManager.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )

        let stem = destination.lastPathComponent
        let staging = parent.appendingPathComponent(
            ".\(stem).terminal-staging-\(UUID().uuidString)"
        )
        let backup = parent.appendingPathComponent(
            ".\(stem).terminal-backup-\(UUID().uuidString)"
        )
        defer { try? fileManager.removeItem(at: staging) }
        try fileManager.createSymbolicLink(
            atPath: staging.path,
            withDestinationPath: sourceURL.standardizedFileURL.path
        )

        let existed = itemType(at: destination) != nil
        if existed {
            try fileManager.moveItem(at: destination, to: backup)
            // Judged after the move, for the reason `removeManaged` gives.
            guard isManaged(backup, kind: kind, sourceURL: sourceURL) else {
                try? fileManager.moveItem(at: backup, to: destination)
                throw IntegrationError.message(
                    "The \(kind.rawValue) integration at \(destination.path) changed while Terminal was installing it."
                )
            }
        }
        do {
            try fileManager.moveItem(at: staging, to: destination)
        } catch {
            if existed, itemType(at: destination) == nil {
                try? fileManager.moveItem(at: backup, to: destination)
            }
            throw error
        }
        if existed { try? fileManager.removeItem(at: backup) }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(
            atPath: url.path,
            isDirectory: &isDirectory
        ) && isDirectory.boolValue
    }

    private static func itemType(at url: URL) -> FileAttributeType? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.type] as? FileAttributeType
    }

    private static func expandedURL(_ path: String, homeURL: URL) -> URL {
        if path == "~" { return homeURL }
        if path.hasPrefix("~/") {
            return homeURL.appendingPathComponent(String(path.dropFirst(2)))
        }
        return URL(fileURLWithPath: path)
    }
}
