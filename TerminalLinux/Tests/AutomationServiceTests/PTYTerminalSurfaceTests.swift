//
//  PTYTerminalSurfaceTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
import WorkspaceModel

/// The test stand-in for the GTK pane must not outlive its own close: its
/// reader thread once went on reading the master's descriptor number after
/// `close()` had freed it, and the next descriptor made — the lowest free
/// number, a `Pipe` for the next command's output — was read empty under the
/// test that made it (`CommandLineTests`' `--force` install, now and then).
@MainActor
struct PTYTerminalSurfaceTests {
    @Test func aClosedSurfaceReadsNothingFromTheDescriptorThatTakesItsNumber() throws {
        let temporary = TemporaryPaths()
        let factory = PTYSurfaceFactory(home: temporary.root.path, temporaryDirectory: temporary.root)
        let message = [UInt8](repeating: UInt8(ascii: "m"), count: 4_096)
        for round in 0..<20 {
            // A program that writes without pause, so the reader is between
            // two reads whenever the surface closes.
            let session = TerminalSession(launch: TerminalSessionLaunch(commandArguments: ["/usr/bin/yes", "flood"]))
            let surface = try #require(factory.makeTerminalSurface(for: session) as? PTYTerminalSurface)
            let deadline = Date().addingTimeInterval(10)
            while !surface.text.contains("flood"), Date() < deadline { usleep(5_000) }
            try #require(surface.text.contains("flood"), "round \(round): the program never wrote")
            surface.close()

            var ends: [Int32] = [-1, -1]
            try #require(pipe(&ends) == 0)
            let written = message.withUnsafeBytes { write(ends[1], $0.baseAddress, $0.count) }
            Glibc.close(ends[1])
            let read = FileHandle(fileDescriptor: ends[0], closeOnDealloc: true).readDataToEndOfFile()
            #expect(written == message.count)
            #expect(read.count == message.count, "round \(round): \(message.count - read.count) bytes read by someone else")
        }
    }
}
