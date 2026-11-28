//
//  ScratchDirectoryTests.swift
//  TerminalLinux
//

import Foundation
import Glibc
import Testing

@testable import TestScratch

/// A scratch directory goes only when the test left it empty, and then by
/// `rmdir`; anything in it stays, and so does everything reachable from it.
struct ScratchDirectoryTests {
    /// What a removal must not reach, made beside the scratch directory and
    /// left behind on purpose: a plain `mkdtemp`, not one of `make`'s.
    private func bystander() throws -> String {
        var template = Array("/tmp/scratch-bystander-XXXXXX".utf8CString)
        let made = template.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress.flatMap { mkdtemp($0) }.map { String(cString: $0) }
        }
        let directory = try #require(made)
        try "keep".write(toFile: "\(directory)/keep.txt", atomically: false, encoding: .utf8)
        return directory
    }

    @Test func anEmptyDirectoryItMadeGoes() throws {
        let root = ScratchDirectory.make(prefix: "scratch-test")
        #expect(root.path.hasPrefix("/tmp/scratch-test-"))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(ScratchDirectory.markerName).path))

        #expect(ScratchDirectory.remove(root))
        #expect(!FileManager.default.fileExists(atPath: root.path))
        // Again, once it is gone: nothing to do, nothing done.
        #expect(!ScratchDirectory.remove(root))
    }

    /// The old removal emptied the tree first. Now a test's files are left
    /// where it put them — a read-only folder too — and so is the directory.
    @Test func aDirectoryWithAnythingInItIsLeftWhole() throws {
        let root = ScratchDirectory.make(prefix: "scratch-test")
        let nested = root.appendingPathComponent("a/b/c")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try "x".write(to: nested.appendingPathComponent("file.txt"), atomically: false, encoding: .utf8)
        #expect(chmod(root.appendingPathComponent("a/b").path, 0o500) == 0)
        defer { chmod(root.appendingPathComponent("a/b").path, 0o700) }

        #expect(!ScratchDirectory.remove(root))
        #expect(FileManager.default.fileExists(atPath: nested.appendingPathComponent("file.txt").path))
        #expect(FileManager.default.fileExists(atPath: root.path))
    }

    /// A link inside, to a directory outside: neither the link nor what it
    /// points at is touched.
    @Test func aLinkInsideIsLeftAndNeverFollowed() throws {
        let outside = try bystander()
        let root = ScratchDirectory.make(prefix: "scratch-test")
        #expect(symlink(outside, root.appendingPathComponent("link").path) == 0)

        #expect(!ScratchDirectory.remove(root))
        var status = stat()
        #expect(lstat(root.appendingPathComponent("link").path, &status) == 0)
        #expect(FileManager.default.contents(atPath: "\(outside)/keep.txt") == Data("keep".utf8))
    }

    @Test func aDirectoryItDidNotMakeIsLeft() throws {
        let other = try bystander()
        #expect(!ScratchDirectory.remove(URL(fileURLWithPath: other, isDirectory: true)))
        #expect(FileManager.default.fileExists(atPath: "\(other)/keep.txt"))
        // Nor anything outside the temporary directory, made or not.
        #expect(ScratchDirectory.refusal("/home") != nil)
        #expect(ScratchDirectory.refusal("/tmp") != nil)
    }

    /// Its marker gone or rewritten, the directory is no longer known to be
    /// the one made.
    @Test func aDirectoryWithoutItsMarkerIsLeft() throws {
        let root = ScratchDirectory.make(prefix: "scratch-test")
        let marker = root.appendingPathComponent(ScratchDirectory.markerName).path
        try "keep".write(to: root.appendingPathComponent("keep.txt"), atomically: false, encoding: .utf8)
        #expect(unlink(marker) == 0)
        #expect(!ScratchDirectory.remove(root))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("keep.txt").path))

        try "someone else's".write(toFile: marker, atomically: false, encoding: .utf8)
        #expect(!ScratchDirectory.remove(root))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("keep.txt").path))
        #expect(FileManager.default.contents(atPath: marker) == Data("someone else's".utf8))
    }

    /// The directory moved away and a link put at its path: the removal
    /// would otherwise walk into wherever the link points.
    @Test func aLinkInThePlaceOfTheDirectoryIsLeft() throws {
        let outside = try bystander()
        let root = ScratchDirectory.make(prefix: "scratch-test")
        let moved = root.path + "-moved"
        #expect(rename(root.path, moved) == 0)
        #expect(symlink(outside, root.path) == 0)

        #expect(!ScratchDirectory.remove(root))
        #expect(FileManager.default.fileExists(atPath: "\(outside)/keep.txt"))
        #expect(FileManager.default.fileExists(atPath: moved))
    }

    /// The homes, the repository and the port's notes are never inside a
    /// removal.
    @Test func theHomesAndTheRepositoryAreProtected() {
        let protected = ScratchDirectory.protectedPaths()
        #expect(protected.contains(NSHomeDirectory()))
        #expect(protected.contains(NSHomeDirectory() + "/.cache/terminal-linux-port"))
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().path
        #expect(protected.contains(repository))
    }
}
