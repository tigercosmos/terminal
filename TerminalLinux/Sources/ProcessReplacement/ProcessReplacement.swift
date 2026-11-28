//
//  ProcessReplacement.swift
//  TerminalLinux
//
//  New on Linux. macOS's relaunch starts a new instance through Launch
//  Services and quits once it is up; here the process replaces itself (see
//  `Relaunch` in the app), and this is how.
//

import Foundation
import Glibc
import TerminalCore

/// Replacing this process with a new run of a program, as Settings' Relaunch
/// Terminal does once the app has quit: by then there is no window left to
/// report a failure in, so everything that could stop it is settled before.
///
/// - The program is opened before the quit begins (`Program.open`) and the
///   open file is what runs (`fexecve`): a program removed, replaced or
///   rebuilt at its path while the quit's prompts are up cannot make the
///   relaunch fail, and the run is of the program that was checked.
/// - Every descriptor but standard input, output and error is marked
///   close-on-exec first, so nothing this process opened — GLib's, GTK's,
///   D-Bus's, a library's that forgot `O_CLOEXEC` — leaks into the new one.
/// - Should the exec still fail, the failure is said, and this process's
///   own program, `/proc/self/exe`, is started instead: the version the
///   user was already running, rather than no app at all.
///
/// Its tests run it in a process of its own (`process-replacement-probe`),
/// since what it does replaces the process that calls it.
public nonisolated enum ProcessReplacement {
    /// The program this process runs, as the kernel holds it: still
    /// startable after its file was removed or replaced.
    public static let selfExecutable = "/proc/self/exe"

    /// A program opened to be run later. The descriptor is `O_CLOEXEC`, so
    /// the programs the app starts meanwhile do not inherit it, and
    /// `fexecve` still runs it: for an ELF program the kernel has the file
    /// before it closes the close-on-exec descriptors. A `#!` script would
    /// not run that way — its interpreter is handed `/proc/self/fd/N`, gone
    /// by then — which is why `open` takes only an ELF program.
    public struct Program: Sendable {
        public let descriptor: Int32
        public let path: String

        /// `path` opened, or why it cannot be run: not there, not
        /// executable by this user, not a regular file, or not an ELF
        /// program — an empty or truncated file with its execute bit set
        /// passes `access(2)` and still fails at exec.
        public static func open(_ path: String) -> Result<Program, ProgramError> {
            guard access(path, X_OK) == 0 else { return .failure(ProgramError(path: path, code: errno)) }
            let descriptor = Glibc.open(path, O_RDONLY | O_CLOEXEC)
            guard descriptor >= 0 else { return .failure(ProgramError(path: path, code: errno)) }
            var info = stat()
            guard fstat(descriptor, &info) == 0 else {
                let code = errno
                Glibc.close(descriptor)
                return .failure(ProgramError(path: path, code: code))
            }
            guard info.st_mode & S_IFMT == S_IFREG else {
                Glibc.close(descriptor)
                return .failure(ProgramError(path: path, code: EACCES))
            }
            var magic = [UInt8](repeating: 0, count: 4)
            let read = pread(descriptor, &magic, magic.count, 0)
            guard read == magic.count, magic == [0x7F, 0x45, 0x4C, 0x46] else {
                Glibc.close(descriptor)
                return .failure(ProgramError(path: path, code: ENOEXEC))
            }
            return .success(Program(descriptor: descriptor, path: path))
        }

        public func close() {
            Glibc.close(descriptor)
        }
    }

    /// Why a program cannot be run: its path and the system's reason, as
    /// `strerror` words it.
    public struct ProgramError: Error, CustomStringConvertible, Sendable {
        public let path: String
        public let code: Int32

        public var description: String { "\(path): \(String(cString: strerror(code)))" }
    }

    /// Replaces this process with `program`, given `arguments` (the first
    /// is its name) and this process's environment. Returns only if
    /// nothing could be started, having told `report` of each failure as it
    /// happened — before the fallback, which would leave no chance to say
    /// it. `fallback` is started when `program` fails, if it is there.
    public static func replace(
        with program: Program, arguments: [String], fallback: String? = selfExecutable,
        report: (String) -> Void
    ) {
        markInheritedDescriptorsCloseOnExec()
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }

        var code = ChildProcessSignals.spawning { fexecve(program.descriptor, &argv, environ) == 0 ? 0 : errno }
        guard let fallback, access(fallback, X_OK) == 0 else {
            report("could not start \(program.path): \(String(cString: strerror(code)))")
            return
        }
        report("could not start \(program.path): \(String(cString: strerror(code))); starting \(fallback) instead")
        code = ChildProcessSignals.spawning { execv(fallback, &argv) == 0 ? 0 : errno }
        report("could not start \(fallback) either: \(String(cString: strerror(code)))")
    }

    /// Marks every open descriptor above standard error close-on-exec,
    /// walking `descriptorDirectory` (`/proc/self/fd`); without `/proc` — a
    /// container or a chroot may have none — every number below the
    /// descriptor limit (`descriptorLimit`). A descriptor another thread
    /// opens after the walk is not covered — by the time a relaunch replaces
    /// the process, its main loop and windows have ended.
    public static func markInheritedDescriptorsCloseOnExec(descriptorDirectory: String = "/proc/self/fd") {
        guard let directory = opendir(descriptorDirectory) else {
            for descriptor in 3..<max(descriptorLimit(), 3) { markCloseOnExec(descriptor) }
            return
        }
        defer { closedir(directory) }
        let own = dirfd(directory)
        while let entry = readdir(directory) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard let descriptor = Int32(name), descriptor > 2, descriptor != own else { continue }
            markCloseOnExec(descriptor)
        }
    }

    /// The most descriptors the walk without `/proc` covers: 2^20, Linux's
    /// default `fs.nr_open`, which no unprivileged process can raise its
    /// limit past — so the walk covers every descriptor a process can have
    /// unless root raised that, and an unlimited limit is not a walk of
    /// billions. About a second of `fcntl` calls at worst, once, at quit.
    public static let descriptorWalkCap: Int32 = 1 << 20

    /// One past the highest descriptor this process can open: its
    /// `RLIMIT_NOFILE` soft limit, which is what `open` and `dup2` are held
    /// to, at most `descriptorWalkCap`.
    public static func descriptorLimit() -> Int32 {
        var limit = rlimit()
        guard getrlimit(__rlimit_resource_t(RLIMIT_NOFILE.rawValue), &limit) == 0 else {
            return min(Int32(clamping: sysconf(Int32(_SC_OPEN_MAX))), descriptorWalkCap)
        }
        // `RLIM_INFINITY`, which Swift cannot import: `(rlim_t) -1`.
        if limit.rlim_cur == rlim_t.max { return descriptorWalkCap }
        return Int32(clamping: min(limit.rlim_cur, rlim_t(descriptorWalkCap)))
    }

    private static func markCloseOnExec(_ descriptor: Int32) {
        let flags = fcntl(descriptor, F_GETFD)
        // Closed meanwhile, or never open.
        guard flags >= 0, flags & FD_CLOEXEC == 0 else { return }
        _ = fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC)
    }
}
