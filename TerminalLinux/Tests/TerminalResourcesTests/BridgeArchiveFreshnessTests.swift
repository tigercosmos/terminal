//
//  BridgeArchiveFreshnessTests.swift
//  TerminalLinux
//

import Foundation
import Testing
@testable import TerminalResources

/// `BridgeArchiveFreshness` over a checkout laid out in a scratch directory,
/// its file times set by hand: the bridge's sources, its archive and a
/// binary linked against it.
struct BridgeArchiveFreshnessTests {
    let scratch: Scratch
    let binary = "TerminalLinux/.build/debug/terminal-linux"

    init() throws {
        scratch = try Scratch()
        try scratch.file("Vendor/alacritty-bridge/Cargo.toml")
        try scratch.file("Vendor/alacritty-bridge/src/lib.rs")
        try scratch.file("Vendor/alacritty-bridge/vendor/alacritty_terminal/src/term/mod.rs")
        try scratch.file(BridgeArchiveFreshness.archive)
        try scratch.file(binary)
        // Sources, then the archive, then the binary: as `make build` leaves them.
        try age("Vendor/alacritty-bridge/Cargo.toml", 300)
        try age("Vendor/alacritty-bridge/src/lib.rs", 300)
        try age("Vendor/alacritty-bridge/vendor/alacritty_terminal/src/term/mod.rs", 300)
        try age(BridgeArchiveFreshness.archive, 200)
        try age(binary, 100)
    }

    /// Sets the file's modification time to `seconds` ago.
    func age(_ relative: String, _ seconds: TimeInterval) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -seconds)], ofItemAtPath: scratch.url(relative).path
        )
    }

    func finding() -> BridgeArchiveFreshness.Finding? {
        BridgeArchiveFreshness.finding(root: scratch.root, executable: scratch.url(binary))
    }

    @Test func aBuildAsMakeLeavesItIsFresh() {
        #expect(finding() == nil)
    }

    @Test func aSourceChangedSinceCargoRanIsFound() throws {
        let changed = "Vendor/alacritty-bridge/vendor/alacritty_terminal/src/term/mod.rs"
        try age(changed, 10)
        #expect(finding() == .sourcesNewerThanArchive(source: scratch.url(changed).path))
        try age(changed, 300)
        try age("Vendor/alacritty-bridge/Cargo.toml", 10)
        #expect(finding() == .sourcesNewerThanArchive(source: scratch.url("Vendor/alacritty-bridge/Cargo.toml").path))
    }

    @Test func anArchiveRebuiltAfterTheLinkIsFound() throws {
        try age(BridgeArchiveFreshness.archive, 50)
        #expect(finding() == .archiveNewerThanBinary)
    }

    @Test func buildOutputInsideTheSourcesIsNotASource() throws {
        try scratch.file("Vendor/alacritty-bridge/vendor/alacritty_terminal/target/debug/output.rlib")
        #expect(finding() == nil)
    }

    @Test func noArchiveIsNoFinding() throws {
        let other = try Scratch()
        try other.file(binary)
        #expect(BridgeArchiveFreshness.finding(root: other.root, executable: other.url(binary)) == nil)
    }

    @Test func eachFindingSaysHowToFixIt() {
        for finding in [BridgeArchiveFreshness.Finding.sourcesNewerThanArchive(source: "x"), .archiveNewerThanBinary] {
            #expect(BridgeArchiveFreshness.message(finding).contains("make build"))
        }
    }
}
