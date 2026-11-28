//
//  main.swift
//  process-replacement-probe
//

import Foundation
import Glibc
import ProcessReplacement

// `ProcessReplacement` in a process of its own, for ProcessReplacementTests:
// what it does replaces the process that calls it, which a test cannot do to
// itself. Not a product anyone runs.
//
//     process-replacement-probe PROGRAM replace|unexecutable ARGUMENT…
//
// opens PROGRAM as a relaunch does, then — while it is open, as a quit's
// prompts would leave it — either moves PROGRAM aside and puts a different
// program at its path (`replace`), or takes its execute permission away
// (`unexecutable`). It opens /dev/null without close-on-exec and prints
// `inherited N`, then replaces itself with PROGRAM and the ARGUMENTs, with
// this program, `/proc/self/exe`, as the fallback.
//
//     process-replacement-probe --again
//
// is that fallback's run: it prints `the probe ran again`.
//
//     process-replacement-probe --walk-without-proc
//
// raises its descriptor limit past 70,000 if it can, leaves /dev/null open
// without close-on-exec at descriptor 70,000, marks descriptors as a
// relaunch does where `/proc` is missing, and prints `descriptor 70000
// close-on-exec` or `descriptor 70000 inherited` — or `limit too low N`
// when it could not get that high.

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = CommandLine.arguments

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("process-replacement-probe: \(message)\n".utf8))
    exit(2)
}

if arguments.count == 2, arguments[1] == "--again" {
    print("the probe ran again")
    exit(0)
}

if arguments.count == 2, arguments[1] == "--walk-without-proc" {
    let high: Int32 = 70_000
    var limit = rlimit()
    if getrlimit(__rlimit_resource_t(RLIMIT_NOFILE.rawValue), &limit) == 0, limit.rlim_cur <= rlim_t(high) {
        limit.rlim_cur = min(limit.rlim_max, rlim_t(high) + 1_000)
        _ = setrlimit(__rlimit_resource_t(RLIMIT_NOFILE.rawValue), &limit)
    }
    guard ProcessReplacement.descriptorLimit() > high else {
        print("limit too low \(ProcessReplacement.descriptorLimit())")
        exit(0)
    }
    let null = open("/dev/null", O_RDONLY)
    guard null >= 0, dup2(null, high) == high else { fail("could not open descriptor \(high)") }
    ProcessReplacement.markInheritedDescriptorsCloseOnExec(descriptorDirectory: "/nonexistent/fd")
    let flags = fcntl(high, F_GETFD)
    print("descriptor \(high) \(flags >= 0 && flags & FD_CLOEXEC != 0 ? "close-on-exec" : "inherited")")
    exit(0)
}
guard arguments.count >= 4 else { fail("usage: PROGRAM replace|unexecutable ARGUMENT…") }
let path = arguments[1]

let program: ProcessReplacement.Program
switch ProcessReplacement.Program.open(path) {
case .success(let opened): program = opened
case .failure(let error): fail("\(error)")
}

switch arguments[2] {
case "replace":
    guard rename(path, path + ".opened") == 0 else { fail("could not move \(path) aside") }
    let replacement = "#!/bin/sh\necho the replacement ran\n"
    guard FileManager.default.createFile(atPath: path, contents: Data(replacement.utf8)), chmod(path, 0o755) == 0
    else { fail("could not put a replacement at \(path)") }
case "unexecutable":
    guard chmod(path, 0o644) == 0 else { fail("could not take \(path)'s execute permission") }
default:
    fail("unknown mode \(arguments[2])")
}

let inherited = open("/dev/null", O_RDONLY)
guard inherited >= 0 else { fail("could not open /dev/null") }
print("inherited \(inherited)")

ProcessReplacement.replace(with: program, arguments: Array(arguments.dropFirst(3))) { message in
    FileHandle.standardError.write(Data("process-replacement-probe: \(message)\n".utf8))
}
exit(3)
