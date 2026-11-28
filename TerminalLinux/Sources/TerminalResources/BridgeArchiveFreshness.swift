//
//  BridgeArchiveFreshness.swift
//  TerminalLinux
//

import Foundation

/// Whether a checkout's build linked the Rust bridge its sources make.
///
/// SwiftPM links `Vendor/alacritty-bridge/target/release/libterminal_alacritty.a`
/// as an opaque input: it neither builds it nor notices it change. `make`
/// runs cargo first and then makes SwiftPM relink (the Makefile's
/// `relink_after_bridge`), but `swift build` on its own after a change to the
/// bridge links whatever archive is there — the old one, if cargo has not
/// run since the change, or the new one into nothing, if cargo ran and no
/// Swift file changed. Either way the app and its tests go on running the
/// old bridge and pass. A debug build says so when it starts (`main.swift`).
///
/// Read from file times alone: the newest file of the crate's sources (its
/// `src/`, `vendor/`, `Cargo.toml`, `Cargo.lock`, `build.rs`) against the
/// archive's, and the archive's against the binary's. No archive, or no
/// checkout, is no finding: the link would have failed, or this is not a
/// build from a checkout.
public nonisolated enum BridgeArchiveFreshness {
    public enum Finding: Equatable, Sendable {
        /// A source of the bridge changed after the archive was built.
        case sourcesNewerThanArchive(source: String)
        /// The archive was rebuilt after this binary was linked.
        case archiveNewerThanBinary
    }

    static let crate = "Vendor/alacritty-bridge"
    static let archive = "\(crate)/target/release/libterminal_alacritty.a"

    /// What is stale for `executable`, a build product of the checkout at
    /// `root`; nil when the two agree, or nothing can be said.
    public static func finding(root: URL, executable: URL, fileManager: FileManager = .default) -> Finding? {
        guard let archiveTime = modificationTime(root.appendingPathComponent(archive).path, fileManager) else {
            return nil
        }
        let crate = root.appendingPathComponent(Self.crate, isDirectory: true)
        if let newest = newestSource(in: crate, fileManager: fileManager), newest.time > archiveTime {
            return .sourcesNewerThanArchive(source: newest.path)
        }
        if let binaryTime = modificationTime(executable.path, fileManager), archiveTime > binaryTime {
            return .archiveNewerThanBinary
        }
        return nil
    }

    /// The running binary's finding, when it is a checkout's build product.
    public static func runningFinding() -> Finding? {
        let executable = AppResources.runningExecutable()
        guard let root = AppResources.checkoutRoot(of: executable.standardizedFileURL) else { return nil }
        return finding(root: root, executable: executable)
    }

    /// What a developer reads on stderr: what is stale, and the one command
    /// that fixes it. Not localized, as no other build diagnostic is.
    public static func message(_ finding: Finding) -> String {
        switch finding {
        case .sourcesNewerThanArchive(let source):
            return "warning: the Rust bridge changed (\(source)) after its archive was built, so this build runs "
                + "the old bridge. Run `make build` (or `make test-linux`), which builds the bridge with cargo "
                + "and relinks; `swift build` alone does neither."
        case .archiveNewerThanBinary:
            return "warning: the Rust bridge's archive was rebuilt after this binary was linked, so this build "
                + "runs the old bridge. Run `make build` (or `make test-linux`) to relink; `swift build` alone "
                + "does not see the archive change."
        }
    }

    /// The newest regular file among the crate's sources, by modification
    /// time; build output (`target/`) is not a source.
    static func newestSource(in crate: URL, fileManager: FileManager) -> (path: String, time: Date)? {
        var newest: (path: String, time: Date)?
        func consider(_ path: String) {
            guard let time = modificationTime(path, fileManager) else { return }
            if newest.map({ time > $0.time }) ?? true { newest = (path, time) }
        }
        for name in ["Cargo.toml", "Cargo.lock", "build.rs"] {
            consider(crate.appendingPathComponent(name).path)
        }
        for directory in ["src", "vendor"] {
            let top = crate.appendingPathComponent(directory, isDirectory: true)
            guard let walk = fileManager.enumerator(atPath: top.path) else { continue }
            while let relative = walk.nextObject() as? String {
                if relative == "target" || relative.hasSuffix("/target") {
                    walk.skipDescendants()
                    continue
                }
                if walk.fileAttributes?[.type] as? FileAttributeType == .typeRegular {
                    consider(top.appendingPathComponent(relative).path)
                }
            }
        }
        return newest
    }

    private static func modificationTime(_ path: String, _ fileManager: FileManager) -> Date? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular
        else { return nil }
        return attributes[.modificationDate] as? Date
    }
}
