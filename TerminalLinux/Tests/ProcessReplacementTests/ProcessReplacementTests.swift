//
//  ProcessReplacementTests.swift
//  TerminalLinux
//

import Foundation
import Glibc
import ProcessReplacement
import TerminalCore
import TestScratch
import Testing

/// Settings' Relaunch Terminal replaces the process, so these run it in the
/// probe's (`process-replacement-probe`), which reports what ran. The
/// program it replaces itself with is a copy of `/bin/sh` in a scratch
/// directory of the test's own, left behind afterwards, as every test's is.
struct ProcessReplacementTests {
    /// The probe beside the test bundle, as SwiftPM builds them.
    static let probe: URL? = {
        guard let test = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe") else {
            return nil
        }
        var directory = URL(fileURLWithPath: test).deletingLastPathComponent()
        // Inside an `.xctest` bundle directory on some layouts.
        if directory.pathExtension == "xctest" { directory.deleteLastPathComponent() }
        let candidate = directory.appendingPathComponent("process-replacement-probe")
        return FileManager.default.isExecutableFile(atPath: candidate.path) ? candidate : nil
    }()

    struct Run {
        var status: Int32
        var output: String
        var errors: String
    }

    /// A new directory holding a copy of `/bin/sh` named `program`.
    private func scratchProgram() throws -> String {
        let program = ScratchDirectory.make(prefix: "process-replacement-test").path + "/program"
        // `/bin/sh` is a symlink to dash on Ubuntu: the program itself.
        let shell = URL(fileURLWithPath: "/bin/sh").resolvingSymlinksInPath().path
        try FileManager.default.copyItem(atPath: shell, toPath: program)
        #expect(chmod(program, 0o755) == 0)
        return program
    }

    private func runProbe(_ arguments: [String]) throws -> Run {
        let probe = try #require(Self.probe, "build process-replacement-probe: `swift build --build-tests` does")
        let process = Process()
        process.executableURL = probe
        process.arguments = arguments
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        try process.runWithDefaultSignals()
        // Bounded: a probe that hangs is a failure, not a stuck suite.
        let deadline = Date().addingTimeInterval(30)
        while process.isRunning, Date() < deadline { usleep(10_000) }
        if process.isRunning { process.terminate() }
        let out = output.fileHandleForReading.readDataToEndOfFile()
        let err = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Run(
            status: process.terminationStatus,
            output: String(decoding: out, as: UTF8.self), errors: String(decoding: err, as: UTF8.self)
        )
    }

    /// The program opened before the quit is the one that runs, though its
    /// path holds another program by the time of the exec.
    @Test func theOpenedProgramRunsThoughItsPathWasReplaced() throws {
        let program = try scratchProgram()
        let run = try runProbe([program, "replace", "sh", "-c", "echo the opened program ran"])
        #expect(run.status == 0, "\(run.errors)")
        #expect(run.output.contains("the opened program ran"), "\(run.output)")
        #expect(!run.output.contains("the replacement ran"), "\(run.output)")
    }

    /// A descriptor this process left open without close-on-exec is not in
    /// the new process; standard input, output and error are.
    @Test func descriptorsLeftOpenDoNotReachTheNewProcess() throws {
        let program = try scratchProgram()
        let script = #"for f in /proc/$$/fd/*; do echo "fd ${f##*/}"; done"#
        let run = try runProbe([program, "replace", "sh", "-c", script])
        #expect(run.status == 0, "\(run.errors)")
        let inherited = try #require(
            run.output.split(separator: "\n").first { $0.hasPrefix("inherited ") }.map { String($0.dropFirst(10)) }
        )
        let descriptors = Set(run.output.split(separator: "\n").filter { $0.hasPrefix("fd ") }.map { String($0.dropFirst(3)) })
        #expect(descriptors.isSuperset(of: ["0", "1", "2"]), "\(run.output)")
        #expect(!descriptors.contains(inherited), "descriptor \(inherited) reached the new process: \(run.output)")
    }

    /// Without `/proc/self/fd` to walk, every number below the descriptor
    /// limit is marked — a descriptor far above the old fixed 65,536 too.
    @Test func withoutProcEveryDescriptorBelowTheLimitIsMarked() throws {
        let run = try runProbe(["--walk-without-proc"])
        #expect(run.status == 0, "\(run.errors)")
        if run.output.hasPrefix("limit too low") {
            // A hard limit below 70,000 leaves no such descriptor to leak.
            print("skipped: \(run.output)")
            return
        }
        #expect(run.output.contains("descriptor 70000 close-on-exec"), "\(run.output)")
    }

    /// The limit the walk goes to: the process's own, within the cap.
    @Test func theDescriptorLimitIsTheProcesss() {
        var limit = rlimit()
        #expect(getrlimit(__rlimit_resource_t(RLIMIT_NOFILE.rawValue), &limit) == 0)
        let expected = limit.rlim_cur == rlim_t.max
            ? ProcessReplacement.descriptorWalkCap
            : Int32(clamping: min(limit.rlim_cur, rlim_t(ProcessReplacement.descriptorWalkCap)))
        #expect(ProcessReplacement.descriptorLimit() == expected)
    }

    /// When the exec fails, it says so and this process's own program runs
    /// instead, from `/proc/self/exe`.
    @Test func aFailedExecSaysSoAndStartsThisProgramAgain() throws {
        let program = try scratchProgram()
        let run = try runProbe([program, "unexecutable", "process-replacement-probe", "--again"])
        #expect(run.status == 0, "\(run.errors)")
        #expect(run.output.contains("the probe ran again"), "\(run.output)")
        #expect(
            run.errors.contains("could not start \(program): Permission denied; starting /proc/self/exe instead"),
            "\(run.errors)"
        )
    }

    /// Opening refuses what an exec would: a missing file, one without the
    /// execute permission, a directory, and an executable file that is not
    /// an ELF program — empty, or a script — which `access(2)` passes.
    @Test func openingRefusesWhatCannotRun() throws {
        let program = try scratchProgram()
        let directory = (program as NSString).deletingLastPathComponent
        let empty = "\(directory)/empty"
        let script = "\(directory)/script"
        let plain = "\(directory)/plain"
        #expect(FileManager.default.createFile(atPath: empty, contents: Data()) && chmod(empty, 0o755) == 0)
        #expect(FileManager.default.createFile(atPath: script, contents: Data("#!/bin/sh\n".utf8)) && chmod(script, 0o755) == 0)
        #expect(FileManager.default.createFile(atPath: plain, contents: Data("x".utf8)) && chmod(plain, 0o644) == 0)
        for path in [empty, script, plain, "\(directory)/missing", directory] {
            if case .success(let opened) = ProcessReplacement.Program.open(path) {
                opened.close()
                Issue.record("opened \(path)")
            }
        }
        guard case .success(let opened) = ProcessReplacement.Program.open(program) else {
            Issue.record("could not open \(program)")
            return
        }
        defer { opened.close() }
        let flags = fcntl(opened.descriptor, F_GETFD)
        #expect(flags >= 0 && flags & FD_CLOEXEC != 0, "the programs started meanwhile do not inherit it")
    }
}
