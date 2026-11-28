//
//  AgentFileSystemTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing

@testable import AgentModel

/// The installers read an agent's settings and their own markers through
/// `smallFile`: the whole of a regular file within the bound, and nothing
/// for anything else — a FIFO planted at the name is refused without
/// blocking.
struct AgentFileSystemTests {
    let root = temporaryDirectory("small-file")

    func file(_ name: String, bytes: Int) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(repeating: UInt8(ascii: "x"), count: bytes).write(to: url)
        return url
    }

    @Test func aRegularFileIsReadWholeUpToTheLimit() throws {
        #expect(AgentFileSystem.smallFile(try file("empty", bytes: 0), limit: 8) == Data())
        #expect(AgentFileSystem.smallFile(try file("at", bytes: 8), limit: 8)?.count == 8)
        #expect(AgentFileSystem.smallFile(try file("past", bytes: 9), limit: 8) == nil)
        // The default bound, at it and one byte past it.
        #expect(AgentFileSystem.smallFile(try file("default", bytes: 256 * 1024))?.count == 256 * 1024)
        #expect(AgentFileSystem.smallFile(try file("large", bytes: 256 * 1024 + 1)) == nil)
    }

    @Test func aLinkIsFollowedAndAnythingButARegularFileRefused() throws {
        let target = try file("target", bytes: 3)
        let link = root.appendingPathComponent("link")
        #expect(symlink(target.path, link.path) == 0)
        #expect(AgentFileSystem.smallFile(link) == Data("xxx".utf8))

        #expect(AgentFileSystem.smallFile(root) == nil)
        #expect(AgentFileSystem.smallFile(root.appendingPathComponent("missing")) == nil)
        let fifo = root.appendingPathComponent("fifo")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        #expect(AgentFileSystem.smallFile(fifo) == nil)
    }
}
