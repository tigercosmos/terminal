//
//  RemoteSaveTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import TestScratch
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// The scripts a remote document reads and writes with, run here by the
/// same `/bin/sh` a Linux host would run them with, in a directory of their
/// own: what a save does to the file, its mode, its links and its
/// neighbours, and what an interrupted or refused save leaves. The ssh
/// round trip around them is the shell check's.
///
/// Part of `RemoteTests`, which is serialized for `RemoteConnections`.
extension RemoteTests {
    private struct Run {
        var status: Int32
        var stdout: Data
        var stderr: String
    }

    /// A fresh directory for one test, left behind rather than deleted as a
    /// tree: `root` in a `ScratchDirectory`, beside its marker, so a test's
    /// listing never sees the marker.
    private func scratch() throws -> String {
        let path = ScratchDirectory.make(prefix: "remote-save").path + "/root"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: path + "/tmp", withIntermediateDirectories: true)
        return path
    }

    /// `script` as the remote `sh` runs it, with `$TMPDIR` in `root/tmp`.
    private func sh(
        _ script: String, _ arguments: [String], input: Data = Data(), in root: String, path: String? = nil,
        shell: String = "/bin/sh"
    ) throws -> Run {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-c", script, "sh"] + arguments
        process.environment = ["PATH": path ?? "/usr/bin:/bin", "TMPDIR": root + "/tmp", "LANG": "C"]
        let stdout = Pipe(), stderr = Pipe()
        process.standardInput = try inputFile(input)
        process.standardOutput = stdout
        process.standardError = stderr
        try process.runWithDefaultSignals()
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        let err = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Run(status: process.terminationStatus, stdout: out, stderr: String(decoding: err, as: UTF8.self))
    }

    private func write(
        _ text: String, to file: String, expected: String?, also: String = "-", in root: String,
        length: Int? = nil, path: String? = nil, identity: String? = nil
    ) throws -> Run {
        let data = Data(text.utf8)
        return try sh(
            RemoteDocumentIO.writeScript, [file, String(length ?? data.count), expected ?? "-", also, identity ?? "-"],
            input: data, in: root, path: path
        )
    }

    /// What a read of `file` says the path is, as a document keeps it.
    private func identity(of file: String, in root: String) throws -> String {
        let read = try sh(RemoteDocumentIO.readScript, [file, "\(FileDocument.maxTextBytes)"], in: root)
        return try #require(RemoteDocumentIO.parseRead(read.stdout, maxBytes: FileDocument.maxTextBytes)?.identity)
    }

    private func contents(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    private func checksum(_ path: String) -> String {
        RemoteDocumentIO.checksum((try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data())
    }

    private func info(_ path: String) -> stat {
        var info = stat()
        _ = lstat(path, &info)
        return info
    }

    /// Everything in `directory` but `tmp`: the script's leftovers.
    private func names(in directory: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).filter { $0 != "tmp" }.sorted()
    }

    // MARK: - Writing

    /// A file of this user's, alone in a directory it can write: replaced
    /// by a rename, its mode kept, nothing left beside it.
    @Test func aSaveReplacesTheFileByARenameKeepingItsMode() throws {
        let root = try scratch()
        let file = root + "/run.sh"
        try Data("echo old\n".utf8).write(to: URL(fileURLWithPath: file))
        chmod(file, 0o750)
        let before = info(file)
        let result = try write("echo new\n", to: file, expected: checksum(file), in: root)
        #expect(result.status == 0, "\(result.stderr)")
        #expect(contents(file) == "echo new\n")
        let after = info(file)
        #expect(after.st_mode & 0o7777 == 0o750, "the mode is kept")
        #expect(after.st_ino != before.st_ino, "a new file renamed into place, not the old one truncated")
        #expect(names(in: root) == ["run.sh"])
        #expect(names(in: root + "/tmp").isEmpty)
    }

    /// The upload is checked against the file once it has arrived, so a
    /// change made during it is not written over.
    @Test func aChangeOnTheHostStopsTheSaveAndKeepsTheHostsCopy() throws {
        let root = try scratch()
        let file = root + "/notes.txt"
        try Data("read\n".utf8).write(to: URL(fileURLWithPath: file))
        let read = checksum(file)
        try Data("changed by an agent\n".utf8).write(to: URL(fileURLWithPath: file))
        let result = try write("mine\n", to: file, expected: read, in: root)
        #expect(RemoteDocumentIO.outcome(status: result.status, stderr: result.stderr) == .conflict)
        #expect(contents(file) == "changed by an agent\n")
        #expect(names(in: root) == ["notes.txt"] && names(in: root + "/tmp").isEmpty)

        let kept = try write("mine\n", to: file, expected: read, also: checksum(file), in: root)
        #expect(kept.status == 0, "a change the user chose Keep over is written over")
        #expect(contents(file) == "mine\n")
    }

    /// A save cut off before all the bytes arrived leaves the file as it was.
    @Test func anInterruptedUploadLeavesTheFileIntact() throws {
        let root = try scratch()
        let file = root + "/notes.txt"
        try Data("as it was\n".utf8).write(to: URL(fileURLWithPath: file))
        let result = try write("half of it", to: file, expected: checksum(file), in: root, length: 100)
        #expect(result.status == 6)
        #expect(contents(file) == "as it was\n")
        #expect(names(in: root) == ["notes.txt"] && names(in: root + "/tmp").isEmpty)
    }

    @Test func aFileDeletedOnTheHostIsReportedAsDeleted() throws {
        let root = try scratch()
        let file = root + "/gone.txt"
        let result = try write("mine\n", to: file, expected: "1 2", in: root)
        #expect(RemoteDocumentIO.outcome(status: result.status, stderr: result.stderr) == .deleted)
        #expect(!FileManager.default.fileExists(atPath: file))
        let kept = try write("mine\n", to: file, expected: "1 2", also: "gone", in: root)
        #expect(kept.status == 0 && contents(file) == "mine\n", "recreated once the user chose to keep their edits")
        #expect(info(file).st_mode & 0o777 == 0o666 & ~currentUmask(), "with the mode a new file gets")
    }

    /// Other hard links see the new bytes: the inode is overwritten in place.
    @Test func aHardLinkedFileIsWrittenInPlace() throws {
        let root = try scratch()
        let file = root + "/a.txt"
        try Data("old\n".utf8).write(to: URL(fileURLWithPath: file))
        link(file, root + "/b.txt")
        let inode = info(file).st_ino
        let result = try write("new and longer\n", to: file, expected: checksum(file), in: root)
        #expect(result.status == 0, "\(result.stderr)")
        #expect(info(file).st_ino == inode && contents(root + "/b.txt") == "new and longer\n")
        #expect(names(in: root) == ["a.txt", "b.txt"], "and the copy of the old bytes is gone again")
    }

    /// A symlink stays a link; the file it ends at is written.
    @Test func aSymlinkStaysALink() throws {
        let root = try scratch()
        let target = root + "/real.txt"
        try Data("old\n".utf8).write(to: URL(fileURLWithPath: target))
        symlink("real.txt", root + "/link.txt")
        let result = try write("new\n", to: root + "/link.txt", expected: checksum(target), in: root)
        #expect(result.status == 0, "\(result.stderr)")
        #expect(info(root + "/link.txt").st_mode & S_IFMT == S_IFLNK)
        #expect(contents(target) == "new\n")
    }

    /// No temporary file can be made beside it: overwritten in place, with
    /// the copy of the old bytes in `$TMPDIR` and gone again after.
    @Test func aFileInADirectoryThisUserCannotWriteIsWrittenInPlace() throws {
        let root = try scratch()
        let directory = root + "/locked"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
        let file = directory + "/config"
        try Data("old\n".utf8).write(to: URL(fileURLWithPath: file))
        chmod(directory, 0o555)
        defer { chmod(directory, 0o755) }
        guard access(directory, W_OK) != 0 else { return } // root writes anywhere
        let result = try write("new\n", to: file, expected: checksum(file), in: root)
        #expect(result.status == 0, "\(result.stderr)")
        #expect(contents(file) == "new\n")
        #expect(names(in: root + "/tmp").isEmpty)
    }

    /// An in-place write that fails part-way puts the old bytes back; when
    /// even that fails, their copy stays on the host and the error names it.
    @Test func aFailedInPlaceWriteNeverLosesTheOnlyGoodCopy() throws {
        let root = try scratch()
        let bin = root + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: false)
        // A `cat` that fails part-way through writing the new bytes into the
        // file and, with `FAIL_RESTORE` there, the old ones back too — read
        // through the backup's descriptor, which names the backup.
        let fake = """
            #!/bin/sh
            case "$2" in
            */terminal-save.*) /bin/cat "$2" | /usr/bin/head -c 3; exit 1;;
            esac
            case "$(readlink -f -- "$2")" in
            *.terminal-backup) [ -e "\(root)/FAIL_RESTORE" ] && { /usr/bin/head -c 1 "$2"; exit 1; };;
            esac
            exec /bin/cat "$@"
            """
        try Data(fake.utf8).write(to: URL(fileURLWithPath: bin + "/cat"))
        chmod(bin + "/cat", 0o755)
        let file = root + "/a.txt"
        try Data("the only good copy\n".utf8).write(to: URL(fileURLWithPath: file))
        link(file, root + "/b.txt") // in place
        let path = "\(bin):/usr/bin:/bin"

        let restored = try write("new bytes\n", to: file, expected: checksum(file), in: root, path: path)
        #expect(restored.status == 5)
        #expect(contents(file) == "the only good copy\n", "the old bytes went back")
        #expect(names(in: root) == ["a.txt", "b.txt", "bin"])

        FileManager.default.createFile(atPath: root + "/FAIL_RESTORE", contents: nil)
        let kept = try write("new bytes\n", to: file, expected: checksum(file), in: root, path: path)
        #expect(kept.status == 9)
        let backup = try #require(kept.stderr.split(separator: "\n").last.map(String.init))
        #expect(backup == root + "/.a.txt.terminal-backup", "beside the file, under a name derived from it")
        #expect(contents(backup) == "the only good copy\n", "the copy is kept, and named")
        guard case .failed(let message) = RemoteDocumentIO.outcome(status: kept.status, stderr: kept.stderr) else {
            throw SaveTestFailure()
        }
        #expect(message.contains(backup))
    }

    // MARK: - Interrupted, raced and unusual saves

    /// A directory of stand-in commands, each a shell script, for `PATH`
    /// in front of the real ones.
    private func fakeBin(in root: String, _ commands: [String: String]) throws -> String {
        let bin = root + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        for (name, body) in commands {
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: URL(fileURLWithPath: bin + "/" + name))
            chmod(bin + "/" + name, 0o755)
        }
        return "\(bin):/usr/bin:/bin"
    }

    /// A `cat` that, when it copies the upload into `target` itself — the
    /// in-place install — writes three bytes and then has the script's
    /// shell sent `signal`, as a connection dropping mid-copy would.
    private func cuttingCat(target: String, signal: String) -> String {
        """
        case "$2" in */terminal-save.*)
          if [ "$(readlink /proc/$$/fd/1)" = "\(target)" ]; then /usr/bin/head -c 3 "$2"; kill -\(signal) $PPID; exit 1; fi;;
        esac
        exec /bin/cat "$@"
        """
    }

    /// The connection drops during the in-place install: the hang-up runs
    /// the trap, which puts the old bytes back and checks them before it
    /// removes anything. So does a termination.
    @Test(arguments: ["HUP", "TERM"])
    func aSignalDuringAnInPlaceInstallPutsTheOldBytesBack(_ signal: String) throws {
        let root = try scratch()
        let file = root + "/a.txt"
        try Data("the old bytes, all of them\n".utf8).write(to: URL(fileURLWithPath: file))
        link(file, root + "/b.txt") // in place
        let path = try fakeBin(in: root, ["cat": cuttingCat(target: file, signal: signal)])
        let result = try write("new bytes\n", to: file, expected: checksum(file), in: root, path: path)
        #expect(result.status == 5, "\(result.stderr)")
        #expect(contents(file) == "the old bytes, all of them\n", "restored, through every link")
        #expect(contents(root + "/b.txt") == "the old bytes, all of them\n")
        #expect(names(in: root) == ["a.txt", "b.txt", "bin"], "and the verified copy gone again")
        #expect(names(in: root + "/tmp").isEmpty)
    }

    /// Killed outright, no trap runs: the file may be partial, but the old
    /// bytes sit at the name derived from it, the next read reports them,
    /// and an in-place save refuses to go on over them until the user has
    /// looked — Terminal never removes that copy.
    @Test func aKilledInPlaceInstallLeavesABackupTheNextReadFinds() throws {
        let root = try scratch()
        let file = root + "/a.txt"
        try Data("the old bytes, all of them\n".utf8).write(to: URL(fileURLWithPath: file))
        link(file, root + "/b.txt")
        let path = try fakeBin(in: root, ["cat": cuttingCat(target: file, signal: "KILL")])
        let killed = try write("new bytes\n", to: file, expected: checksum(file), in: root, path: path)
        #expect(killed.status == SIGKILL)
        let backup = root + "/.a.txt.terminal-backup"
        #expect(contents(backup) == "the old bytes, all of them\n", "the old bytes at the derived name")

        let read = try sh(RemoteDocumentIO.readScript, [file, "100"], in: root)
        let parsed = try #require(RemoteDocumentIO.parseRead(read.stdout, maxBytes: 99))
        #expect(read.status == 0 && parsed.leftoverBackup == backup, "the next read names it")
        #expect(parsed.data == Data("new".utf8), "and the bytes are the partial file's")

        // The killed run's lock is still there: the next save says so and
        // leaves it, for only the user can tell it from a running save.
        let lock = try #require(names(in: root + "/tmp").first { $0.hasPrefix("terminal-lock.") })
        let busy = try write("new bytes\n", to: file, expected: checksum(file), in: root)
        #expect(busy.status == 14 && busy.stderr.hasSuffix(root + "/tmp/" + lock), "\(busy.status) \(busy.stderr)")
        #expect(RemoteDocumentIO.outcome(status: busy.status, stderr: busy.stderr) == .busy(root + "/tmp/" + lock))
        #expect(FileManager.default.fileExists(atPath: root + "/tmp/" + lock) && contents(file) == "new")
        #expect(rmdir(root + "/tmp/" + lock) == 0, "the user removes it")

        let refused = try write("new bytes\n", to: file, expected: checksum(file), in: root)
        #expect(refused.status == 10 && refused.stderr.hasSuffix(backup))
        guard case .failed(let message) = RemoteDocumentIO.outcome(status: refused.status, stderr: refused.stderr) else {
            throw SaveTestFailure()
        }
        #expect(message.contains(backup))
        #expect(contents(backup) == "the old bytes, all of them\n" && contents(file) == "new", "nothing touched")
        // The killed run's upload is all that leaks; the refused run took
        // its own away, and its lock.
        #expect(names(in: root + "/tmp").count == 1)
    }

    /// A directory this user cannot write keeps its backup in `$TMPDIR`,
    /// under a name derived from the file's path, which a read finds too.
    @Test func aBackupOutsideTheDirectoryIsFoundByItsDerivedName() throws {
        let root = try scratch()
        let directory = root + "/locked"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
        let file = directory + "/config"
        try Data("old config\n".utf8).write(to: URL(fileURLWithPath: file))
        chmod(directory, 0o555)
        defer { chmod(directory, 0o755) }
        guard access(directory, W_OK) != 0 else { return } // root writes anywhere
        let path = try fakeBin(in: root, ["cat": cuttingCat(target: file, signal: "KILL")])
        _ = try write("new config\n", to: file, expected: checksum(file), in: root, path: path)
        let kept = names(in: root + "/tmp").filter { $0.hasPrefix("terminal-backup.\(getuid()).") }
        #expect(kept.count == 1)
        // Named from the path's SHA-256, which no two paths share; a CRC's
        // 32 bits two paths of the same length can be made to.
        let digest = String(kept.first?.dropFirst("terminal-backup.\(getuid()).".count) ?? "")
        #expect(digest.count == 64 && digest.allSatisfy(\.isHexDigit), "\(digest)")
        let read = try sh(RemoteDocumentIO.readScript, [file, "100"], in: root)
        let parsed = try #require(RemoteDocumentIO.parseRead(read.stdout, maxBytes: 99))
        #expect(parsed.leftoverBackup == root + "/tmp/" + (kept.first ?? "-"))
        #expect(contents(root + "/tmp/" + (kept.first ?? "-")) == "old config\n")
    }

    /// A new file whose name leaves no room for the long temporary name
    /// still goes through a rename, so a copy failing part-way leaves no
    /// file at all — and the script says the save failed.
    @Test func aNewFileNearTheNameLimitIsNeverLeftPartial() throws {
        let root = try scratch()
        let file = root + "/" + String(repeating: "n", count: 250)
        let path = try fakeBin(in: root, ["cat": """
            case "$2" in */terminal-save.*) /usr/bin/head -c 3 "$2"; exit 1;; esac
            exec /bin/cat "$@"
            """])
        let failed = try write("brand new\n", to: file, expected: nil, in: root, path: path)
        #expect(failed.status == 5)
        #expect(!FileManager.default.fileExists(atPath: file), "no partial file under the real name")
        #expect(names(in: root) == ["bin"] && names(in: root + "/tmp").isEmpty)

        let saved = try write("brand new\n", to: file, expected: nil, in: root)
        #expect(saved.status == 0 && contents(file) == "brand new\n", "and with a working copy it is made")
        #expect(names(in: root).count == 2)
    }

    /// Where no temporary file can be made beside it at all, a new file is
    /// written in place: a failure removes it again only while it is still
    /// exactly what the script wrote, and otherwise names it.
    @Test func aNewFileWrittenInPlaceIsRemovedOnlyWhileItIsTheScriptsOwn() throws {
        let root = try scratch()
        let file = root + "/new.txt"
        let noTemporaryBeside = """
            case "$1" in "\(root)/tmp/"*) exec /usr/bin/mktemp "$@";; esac
            exit 1
            """
        let ownPath = try fakeBin(in: root, ["mktemp": noTemporaryBeside, "cat": """
            case "$2" in */terminal-save.*) /usr/bin/head -c 3 "$2"; exit 1;; esac
            exec /bin/cat "$@"
            """])
        let own = try write("brand new\n", to: file, expected: nil, in: root, path: ownPath)
        #expect(own.status == 5)
        #expect(!FileManager.default.fileExists(atPath: file), "its own partial file is removed")
        #expect(names(in: root + "/tmp").isEmpty)

        // Something else writes into it before the script can look.
        let otherPath = try fakeBin(in: root, ["mktemp": noTemporaryBeside, "cat": """
            case "$2" in */terminal-save.*) /usr/bin/head -c 3 "$2"; printf "theirs"; exit 1;; esac
            exec /bin/cat "$@"
            """])
        let other = try write("brand new\n", to: file, expected: nil, in: root, path: otherPath)
        #expect(other.status == 11 && other.stderr.hasSuffix(file))
        #expect(contents(file) == "bratheirs", "left alone, and named")
    }

    /// The path becomes a directory just before the rename: `mv -T`
    /// refuses to put the file inside it, and the save is a conflict with
    /// the directory, and the file moved aside, untouched.
    @Test func aPathReplacedByADirectoryBeforeTheRenameIsAConflict() throws {
        let root = try scratch()
        let file = root + "/notes.txt"
        try Data("as it was\n".utf8).write(to: URL(fileURLWithPath: file))
        let path = try fakeBin(in: root, ["mv": """
            case "$1" in --help) exec /bin/mv "$@";; esac
            /bin/mv -- "\(file)" "\(root)/aside.txt"; /bin/mkdir -- "\(file)"
            exec /bin/mv "$@"
            """])
        let result = try write("mine\n", to: file, expected: checksum(file), in: root, path: path)
        #expect(RemoteDocumentIO.outcome(status: result.status, stderr: result.stderr) == .conflict, "\(result.status) \(result.stderr)")
        #expect(info(file).st_mode & S_IFMT == S_IFDIR && names(in: file).isEmpty, "nothing put inside the directory")
        #expect(contents(root + "/aside.txt") == "as it was\n")
        #expect(names(in: root) == ["aside.txt", "bin", "notes.txt"] && names(in: root + "/tmp").isEmpty)
    }

    /// Replaced by a directory between the checksum and the rename's last
    /// look: a conflict too.
    @Test func aPathReplacedByADirectoryAfterTheChecksumIsAConflict() throws {
        let root = try scratch()
        let file = root + "/notes.txt"
        try Data("as it was\n".utf8).write(to: URL(fileURLWithPath: file))
        // Only the checksum of the file itself, read from its standard input.
        let path = try fakeBin(in: root, ["cksum": """
            [ "$(readlink /proc/$$/fd/0)" = "\(file)" ] || exec /usr/bin/cksum "$@"
            /usr/bin/cksum "$@"
            /bin/mv -- "\(file)" "\(root)/aside.txt" && /bin/mkdir -- "\(file)"
            exit 0
            """])
        let result = try write("mine\n", to: file, expected: checksum(file), in: root, path: path)
        #expect(result.status == 7, "\(result.stderr)")
        #expect(info(file).st_mode & S_IFMT == S_IFDIR && names(in: file).isEmpty)
        #expect(names(in: root) == ["aside.txt", "bin", "notes.txt"])
    }

    /// A host whose `mv` has no `-T`: a directory appearing after the last
    /// look takes the new file inside it, and the save says where rather
    /// than reporting success.
    @Test func withoutMvTADirectoryThatAppearsAtTheLastMomentIsReported() throws {
        let root = try scratch()
        let file = root + "/notes.txt"
        try Data("as it was\n".utf8).write(to: URL(fileURLWithPath: file))
        let path = try fakeBin(in: root, ["mv": """
            case "$1" in --help) echo "Usage: mv [-fin] SOURCE DEST" >&2; exit 1;; -T) echo "mv: unknown option -- T" >&2; exit 1;; esac
            /bin/mv -- "\(file)" "\(root)/aside.txt"; /bin/mkdir -- "\(file)"
            exec /bin/mv "$@"
            """])
        let result = try write("mine\n", to: file, expected: checksum(file), in: root, path: path)
        #expect(result.status == 12)
        let inside = try #require(result.stderr.split(separator: "\n").last.map(String.init))
        #expect(inside.hasPrefix(file + "/.notes.txt.") && contents(inside) == "mine\n", "the bytes are where it says")
        guard case .failed = RemoteDocumentIO.outcome(status: result.status, stderr: result.stderr) else {
            throw SaveTestFailure()
        }
        #expect(contents(root + "/aside.txt") == "as it was\n")
    }

    /// `user.*` attributes survive an atomic save: carried by `cp`, the
    /// file still replaced by a rename.
    @Test func anExtendedAttributeSurvivesAnAtomicSave() throws {
        let root = try scratch()
        let file = root + "/notes.txt"
        try Data("old\n".utf8).write(to: URL(fileURLWithPath: file))
        guard setAttribute("user.note", "important", on: file) else { return } // no user attributes here
        let before = info(file).st_ino
        let result = try write("new\n", to: file, expected: checksum(file), in: root)
        #expect(result.status == 0, "\(result.stderr)")
        #expect(contents(file) == "new\n" && info(file).st_ino != before, "replaced by a rename")
        #expect(ExtendedAttributes.value(ofPath: file, name: "user.note") == Array("important".utf8))
        #expect(names(in: root) == ["notes.txt"])
    }

    /// A `cp` that cannot carry attributes, and no `getfattr` to say there
    /// are none: the file is written in place, which keeps them.
    @Test func anExtendedAttributeACopyCannotCarryKeepsTheFileInPlace() throws {
        let root = try scratch()
        let file = root + "/notes.txt"
        try Data("old\n".utf8).write(to: URL(fileURLWithPath: file))
        guard setAttribute("user.note", "important", on: file) else { return }
        let before = info(file).st_ino
        let path = try fakeBin(in: root, ["cp": """
            case "$*" in *--preserve*) echo "cp: unrecognized option" >&2; exit 1;; esac
            exec /bin/cp "$@"
            """])
        let result = try write("new\n", to: file, expected: checksum(file), in: root, path: path)
        #expect(result.status == 0, "\(result.stderr)")
        #expect(contents(file) == "new\n" && info(file).st_ino == before, "overwritten in place")
        #expect(ExtendedAttributes.value(ofPath: file, name: "user.note") == Array("important".utf8))
        #expect(names(in: root) == ["bin", "notes.txt"])
    }

    /// `getfattr`, where the host has it, sees a copy whose attributes did
    /// not come out the same, and the file is written in place instead.
    @Test func attributesThatDifferOnTheCopyKeepTheFileInPlace() throws {
        let root = try scratch()
        let file = root + "/notes.txt"
        try Data("old\n".utf8).write(to: URL(fileURLWithPath: file))
        let before = info(file).st_ino
        // Reports an attribute on the real file only.
        let path = try fakeBin(in: root, ["getfattr": """
            for last; do :; done
            [ "$last" = "\(file)" ] && printf "# file: %s\\nuser.note=0x01\\n\\n" "$last"
            exit 0
            """])
        let result = try write("new\n", to: file, expected: checksum(file), in: root, path: path)
        #expect(result.status == 0, "\(result.stderr)")
        #expect(contents(file) == "new\n" && info(file).st_ino == before)
        #expect(names(in: root) == ["bin", "notes.txt"])
    }

    /// The app's scripts never force, recurse or match a pattern when they
    /// remove or move: `rm --` and `mv --`/`mv -T --` on one quoted name.
    @Test func theScriptsNeverForceOrRecurse() {
        let scripts = [
            RemoteDocumentIO.writeScript, RemoteDocumentIO.readScript, RemoteDocumentIO.stateScript,
            RemoteDocumentIO.probeScript,
        ]
        for script in scripts {
            let words = script.split(whereSeparator: { $0 == " " || $0 == ";" })
            for (index, word) in words.enumerated() where ["rm", "mv", "rmdir", "ln"].contains(word) {
                let next = words.dropFirst(index + 1).prefix(1).first.map(String.init) ?? ""
                let allowed = word == "mv" ? ["--", "-T", "--help"] : ["--"]
                #expect(allowed.contains(next), "\(word) \(next)")
            }
            #expect(!script.contains("-rf") && !script.contains("rm -f") && !script.contains("mv -f"))
            #expect(!script.contains("'"), "the command line single-quotes the script")
            // csh expands `!` followed by anything but a space or `=`.
            for (index, character) in script.enumerated() where character == "!" {
                let next = script.dropFirst(index + 1).first
                #expect(next == " " || next == "=", "\(script.dropFirst(index).prefix(12))")
            }
        }
    }

    // MARK: - What the path is

    /// The file the editor read replaced by a link to another file that
    /// holds the very same bytes: the checksum passes, but the path is not
    /// what was read, and the other file is not written — Overwrite
    /// included.
    @Test(arguments: [false, true])
    func aFileReplacedByALinkToTheSameBytesIsRefused(overwriting: Bool) throws {
        let root = try scratch()
        let file = root + "/config", other = root + "/other"
        try Data("same\n".utf8).write(to: URL(fileURLWithPath: file))
        let read = try identity(of: file, in: root)
        let sum = checksum(file)
        try Data("same\n".utf8).write(to: URL(fileURLWithPath: other))
        #expect(rename(file, root + "/aside") == 0 && symlink(other, file) == 0)
        let result = try write("mine\n", to: file, expected: overwriting ? nil : sum, in: root, identity: read)
        #expect(result.status == 13, "\(result.status) \(result.stderr)")
        #expect(RemoteDocumentIO.outcome(status: result.status, stderr: result.stderr) == .replaced)
        #expect(contents(other) == "same\n" && contents(root + "/aside") == "same\n", "neither file written")
        #expect(info(file).st_mode & S_IFMT == S_IFLNK)
        #expect(names(in: root + "/tmp").isEmpty, "refused before any upload or lock")
    }

    /// A link pointed at another file, or a directory above the file swapped
    /// for a link: refused the same way.
    @Test func aLinkPointedElsewhereOrADirectorySwappedIsRefused() throws {
        let root = try scratch()
        for name in ["one", "two", "dir", "elsewhere"] {
            try FileManager.default.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: false)
        }
        for name in ["one", "two", "dir", "elsewhere"] {
            try Data("same\n".utf8).write(to: URL(fileURLWithPath: root + "/\(name)/f"))
        }
        symlink("one/f", root + "/link")
        let linkRead = try identity(of: root + "/link", in: root)
        #expect(unlink(root + "/link") == 0 && symlink("two/f", root + "/link") == 0)
        let repointed = try write("mine\n", to: root + "/link", expected: checksum(root + "/one/f"), in: root, identity: linkRead)
        #expect(repointed.status == 13)

        let fileRead = try identity(of: root + "/dir/f", in: root)
        #expect(rename(root + "/dir", root + "/dir.old") == 0 && symlink("elsewhere", root + "/dir") == 0)
        let swapped = try write("mine\n", to: root + "/dir/f", expected: checksum(root + "/dir.old/f"), in: root, identity: fileRead)
        #expect(swapped.status == 13)
        for name in ["one", "two", "dir.old", "elsewhere"] { #expect(contents(root + "/\(name)/f") == "same\n") }

        // Still what it was: saved, through the link, which stays a link.
        let kept = try write("mine\n", to: root + "/link", expected: checksum(root + "/two/f"), in: root,
                             identity: try identity(of: root + "/link", in: root))
        #expect(kept.status == 0 && contents(root + "/two/f") == "mine\n" && info(root + "/link").st_mode & S_IFMT == S_IFLNK)
    }

    /// A link put at the path after the checksum, during an in-place save:
    /// the descriptor opened is not the file at the path any more, and
    /// nothing is written — not the file the link leads to.
    @Test func aLinkPutInDuringAnInPlaceSaveIsNotFollowed() throws {
        let root = try scratch()
        let file = root + "/a.txt", other = root + "/other.txt"
        try Data("old\n".utf8).write(to: URL(fileURLWithPath: file))
        link(file, root + "/b.txt") // in place
        try Data("not yours\n".utf8).write(to: URL(fileURLWithPath: other))
        // The checksum of the file, then the swap: as an agent's, by a
        // rename, so there is no moment without either.
        let path = try fakeBin(in: root, ["cksum": """
            case "$(readlink /proc/$$/fd/0)" in "\(file)" | */fd/4) ;; *) exec /usr/bin/cksum "$@";; esac
            /usr/bin/cksum "$@"
            /bin/ln -s -- "\(other)" "\(root)/swap" && /bin/mv -T -- "\(root)/swap" "\(file)"
            exit 0
            """])
        let result = try write("mine\n", to: file, expected: checksum(file), in: root, path: path,
                               identity: try identity(of: file, in: root))
        #expect(result.status == 7, "\(result.status) \(result.stderr)")
        #expect(contents(other) == "not yours\n" && contents(root + "/b.txt") == "old\n")
        #expect(names(in: root) == ["a.txt", "b.txt", "bin", "other.txt"], "and the copy of the old bytes gone again")
        #expect(names(in: root + "/tmp").isEmpty)
    }

    /// The same, in the last instant — after the path's final check, before
    /// the bytes go in: the write goes through the descriptor opened on the
    /// file, never through the link. (The file itself is no longer at the
    /// path then; the save cannot tell, which is the window that remains.)
    @Test func aLinkPutInAtTheLastMomentIsNotWrittenThrough() throws {
        let root = try scratch()
        let file = root + "/a.txt", other = root + "/other.txt"
        try Data("old\n".utf8).write(to: URL(fileURLWithPath: file))
        link(file, root + "/b.txt") // in place
        try Data("not yours\n".utf8).write(to: URL(fileURLWithPath: other))
        // The path's own device and inode asked for the second time — the
        // final check — and then the swap.
        let path = try fakeBin(in: root, ["stat": """
            for last; do :; done
            /usr/bin/stat "$@" || exit 1
            case "$*" in "-c %d:%i -- \(file)") ;; *) exit 0;; esac
            echo x >> "\(root)/tmp/asked"
            [ "$(/usr/bin/wc -l < "\(root)/tmp/asked")" = 2 ] || exit 0
            /bin/ln -s -- "\(other)" "\(root)/swap" && /bin/mv -T -- "\(root)/swap" "\(file)"
            exit 0
            """])
        let result = try write("mine\n", to: file, expected: checksum(file), in: root, path: path,
                               identity: try identity(of: file, in: root))
        #expect(result.status == 0, "\(result.status) \(result.stderr)")
        #expect(info(file).st_mode & S_IFMT == S_IFLNK, "the link was put in")
        #expect(contents(other) == "not yours\n", "the link's file is never written")
        #expect(contents(root + "/b.txt") == "mine\n", "the file opened is")
    }

    /// A host's `/bin/sh` may be dash, bash or BusyBox: the write, both
    /// ways, the lock and the held identity under each one found here.
    @Test(arguments: ["/bin/sh", "/bin/bash", "/usr/bin/busybox"])
    func theWriteScriptRunsUnderEachShell(_ shell: String) throws {
        guard FileManager.default.isExecutableFile(atPath: shell) else { return }
        let root = try scratch()
        let shellPath = shell.hasSuffix("busybox") ? try busyboxSh(in: root) : nil
        func save(_ text: String, _ file: String, identity: String? = nil) throws -> Run {
            let data = Data(text.utf8)
            return try sh(
                RemoteDocumentIO.writeScript, [file, String(data.count), checksum(file), "-", identity ?? "-"],
                input: data, in: root, shell: shellPath ?? shell
            )
        }
        let file = root + "/a.txt"
        try Data("one\n".utf8).write(to: URL(fileURLWithPath: file))
        let renamed = try save("two\n", file, identity: try identity(of: file, in: root))
        #expect(renamed.status == 0 && contents(file) == "two\n", "\(shell): \(renamed.status) \(renamed.stderr)")
        link(file, root + "/b.txt")
        let inPlace = try save("three\n", file)
        #expect(inPlace.status == 0 && contents(root + "/b.txt") == "three\n", "\(shell): \(inPlace.status) \(inPlace.stderr)")
        #expect(names(in: root).filter { $0.hasPrefix(".") }.isEmpty && names(in: root + "/tmp").isEmpty)
        let read = try identity(of: file, in: root)
        symlink(file, root + "/c.txt")
        #expect(rename(root + "/c.txt", root + "/b.txt") == 0)
        #expect(try save("four\n", root + "/b.txt", identity: "f" + (FileConfinement.resolved(root) ?? root) + "/b.txt").status == 13)
        #expect(read.hasPrefix("f/") && contents(file) == "three\n")
    }

    /// BusyBox runs as `sh` only under that name: a link to it, in a
    /// directory of the test's own.
    private func busyboxSh(in root: String) throws -> String {
        let directory = root + "/busybox"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
        symlink("/usr/bin/busybox", directory + "/sh")
        return directory + "/sh"
    }

    // MARK: - One save at a time

    /// A lock that is there — another save, or one killed before it could
    /// let go — refuses the save, names the lock and leaves it.
    @Test func aSaveWhoseLockIsTakenIsRefused() throws {
        let root = try scratch()
        let file = root + "/notes.txt"
        try Data("as it was\n".utf8).write(to: URL(fileURLWithPath: file))
        let first = try write("one\n", to: file, expected: checksum(file), in: root)
        #expect(first.status == 0 && names(in: root + "/tmp").isEmpty, "a save lets go of its lock")
        // The lock's name, as the script derives it.
        let probe = try sh(RemoteDocumentIO.helpers + "; printf %s \"terminal-lock.$(id -u).$(nm \"$1\")\"",
                           [try #require(FileConfinement.resolved(file))], in: root)
        let lock = root + "/tmp/" + String(decoding: probe.stdout, as: UTF8.self)
        #expect(mkdir(lock, 0o700) == 0)
        let refused = try write("two\n", to: file, expected: checksum(file), in: root)
        #expect(refused.status == 14 && refused.stderr.hasSuffix(lock), "\(refused.status) \(refused.stderr)")
        #expect(contents(file) == "one\n" && FileManager.default.fileExists(atPath: lock))
        let probed = try sh(RemoteDocumentIO.probeScript, [file, "-"], in: root)
        #expect(probed.status == 14 && probed.stderr.hasSuffix(lock), "the probe sees it too")
        #expect(rmdir(lock) == 0)
        let answered = try sh(RemoteDocumentIO.probeScript, [file, "-"], in: root)
        #expect(answered.status == 0 && String(decoding: answered.stdout, as: UTF8.self).hasPrefix(checksum(file).split(separator: " ")[0]))
    }

    /// The connection dropping during the upload — a hang-up before any
    /// trap of the install's — ends the save with everything it made
    /// removed again, its lock included, so the next save is not refused.
    @Test func aHangUpDuringTheUploadLetsGoOfTheLock() throws {
        let root = try scratch()
        let file = root + "/notes.txt"
        try Data("as it was\n".utf8).write(to: URL(fileURLWithPath: file))
        let path = try fakeBin(in: root, ["cat": """
            if [ "$#" = 0 ]; then
              case "$(readlink /proc/$$/fd/1)" in */terminal-save.*) kill -HUP $PPID;; esac
            fi
            exec /bin/cat "$@"
            """])
        let cut = try write("mine\n", to: file, expected: checksum(file), in: root, path: path)
        #expect(cut.status == 5, "\(cut.status) \(cut.stderr)")
        #expect(contents(file) == "as it was\n")
        #expect(names(in: root) == ["bin", "notes.txt"] && names(in: root + "/tmp").isEmpty, "\(names(in: root + "/tmp"))")
        let next = try write("mine\n", to: file, expected: checksum(file), in: root)
        #expect(next.status == 0 && contents(file) == "mine\n")
    }

    /// Two in-place saves of one file at once — a retry after a timeout,
    /// while the first is still installing: the second is refused before it
    /// touches anything, and the first finishes, its trap never reverting
    /// the other's work, because there is no other's work.
    @Test func twoOverlappingSavesOfOneFileAreSerialized() throws {
        let root = try scratch()
        let file = root + "/a.txt"
        try Data("old\n".utf8).write(to: URL(fileURLWithPath: file))
        link(file, root + "/b.txt") // in place
        // The first save's install waits until it is let go.
        let path = try fakeBin(in: root, ["cat": """
            case "$2" in */terminal-save.*)
              if [ "$(readlink /proc/$$/fd/1)" = "\(file)" ] && [ ! -e "\(root)/held" ]; then
                : > "\(root)/held"; while [ ! -e "\(root)/go" ]; do /bin/sleep 0.05; done
              fi;;
            esac
            exec /bin/cat "$@"
            """])
        let firstData = Data("first\n".utf8)
        let first = try start(
            RemoteDocumentIO.writeScript, [file, String(firstData.count), checksum(file), "-", "-"],
            input: firstData, in: root, path: path
        )
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: root + "/held"), Date() < deadline { usleep(20_000) }
        #expect(FileManager.default.fileExists(atPath: root + "/held"), "the first save is installing")
        let second = try write("second\n", to: file, expected: checksum(file), in: root, path: path)
        #expect(second.status == 14, "\(second.status) \(second.stderr)")
        FileManager.default.createFile(atPath: root + "/go", contents: nil)
        let finished = first.wait()
        #expect(finished.status == 0, "\(finished.stderr)")
        #expect(contents(file) == "first\n" && contents(root + "/b.txt") == "first\n")
        #expect(names(in: root) == ["a.txt", "b.txt", "bin", "go", "held"] && names(in: root + "/tmp").isEmpty)
    }

    /// A hang-up in the moment after the new bytes are all in the file: the
    /// save was complete, and the trap keeps it rather than putting the old
    /// bytes back.
    @Test func aHangUpJustAfterASuccessfulInPlaceWriteKeepsTheSave() throws {
        let root = try scratch()
        let file = root + "/a.txt"
        try Data("old\n".utf8).write(to: URL(fileURLWithPath: file))
        link(file, root + "/b.txt") // in place
        // The comparison that proves the write, and then the hang-up.
        let path = try fakeBin(in: root, ["cmp": """
            case "$3" in */terminal-save.*)
              if [ "$(readlink -f -- "$4")" = "\(file)" ] && [ ! -e "\(root)/hung" ]; then
                /usr/bin/cmp "$@" || exit 1; : > "\(root)/hung"; kill -HUP $PPID; exit 0
              fi;;
            esac
            exec /usr/bin/cmp "$@"
            """])
        let result = try write("new and longer\n", to: file, expected: checksum(file), in: root, path: path)
        #expect(FileManager.default.fileExists(atPath: root + "/hung"))
        #expect(result.status == 0, "\(result.status) \(result.stderr)")
        #expect(contents(file) == "new and longer\n" && contents(root + "/b.txt") == "new and longer\n")
        #expect(names(in: root) == ["a.txt", "b.txt", "bin", "hung"] && names(in: root + "/tmp").isEmpty)
    }

    /// Another file put at the backup's name before a hang-up: the restore
    /// copies back the backup the script made — the one its descriptor
    /// holds — and leaves the other file where it is.
    @Test func aRestoreNeverCopiesInAFilePutAtTheBackupsName() throws {
        let root = try scratch()
        let file = root + "/a.txt"
        let original = "the only good copy\n"
        try Data(original.utf8).write(to: URL(fileURLWithPath: file))
        link(file, root + "/b.txt") // in place
        let backup = root + "/.a.txt.terminal-backup"
        let path = try fakeBin(in: root, ["cat": """
            case "$2" in */terminal-save.*)
              if [ "$(readlink /proc/$$/fd/1)" = "\(file)" ]; then
                /usr/bin/head -c 3 "$2"
                printf "planted\\n" > "\(root)/planted" && /bin/mv -T -- "\(root)/planted" "\(backup)"
                kill -HUP $PPID; exit 1
              fi;;
            esac
            exec /bin/cat "$@"
            """])
        let result = try write("new bytes\n", to: file, expected: checksum(file), in: root, path: path)
        #expect(result.status == 5, "\(result.status) \(result.stderr)")
        #expect(contents(file) == original && contents(root + "/b.txt") == original, "the real old bytes went back")
        #expect(contents(backup) == "planted\n", "and the file put there is not the script's to remove")
    }

    /// The derived backup name made, and then not provable as the copy:
    /// removed again — while it is the copy — so it does not block every
    /// later save as a leftover.
    @Test func aBackupThatFailsItsCheckLeavesNoDerivedName() throws {
        let root = try scratch()
        let file = root + "/a.txt"
        try Data("old\n".utf8).write(to: URL(fileURLWithPath: file))
        link(file, root + "/b.txt") // in place
        // Neither `stat` nor `ls` can say what is at the derived names.
        let refuse = """
            for last; do :; done
            case "$last" in *.terminal-backup | */terminal-backup.[0-9]*) exit 1;; esac
            """
        let path = try fakeBin(in: root, [
            "stat": refuse + "\nexec /usr/bin/stat \"$@\"", "ls": refuse + "\nexec /bin/ls \"$@\"",
        ])
        let result = try write("new\n", to: file, expected: checksum(file), in: root, path: path)
        #expect(result.status == 5, "\(result.status) \(result.stderr)")
        #expect(contents(file) == "old\n")
        #expect(names(in: root) == ["a.txt", "b.txt", "bin"])
        #expect(names(in: root + "/tmp").isEmpty)
        let next = try write("new\n", to: file, expected: checksum(file), in: root)
        #expect(next.status == 0 && contents(file) == "new\n", "and the next save is not refused for a leftover")
    }

    private struct Started {
        let process: Process
        let stdout: Pipe
        let stderr: Pipe

        func wait() -> Run {
            let out = stdout.fileHandleForReading.readDataToEndOfFile()
            let err = stderr.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return Run(status: process.terminationStatus, stdout: out, stderr: String(decoding: err, as: UTF8.self))
        }
    }

    /// `sh`, without waiting for it.
    private func start(_ script: String, _ arguments: [String], input: Data, in root: String, path: String) throws -> Started {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "sh"] + arguments
        process.environment = ["PATH": path, "TMPDIR": root + "/tmp", "LANG": "C"]
        let stdout = Pipe(), stderr = Pipe()
        process.standardInput = try inputFile(input)
        process.standardOutput = stdout
        process.standardError = stderr
        try process.runWithDefaultSignals()
        return Started(process: process, stdout: stdout, stderr: stderr)
    }

    /// `input` as a file to read standard input from: a script that refuses
    /// before reading it — a lock taken — would leave a pipe's writer to
    /// SIGPIPE. Under a directory of its own, left behind, so a test's
    /// listing of its scratch directory never sees it.
    private func inputFile(_ input: Data) throws -> FileHandle {
        let file = ScratchDirectory.make(prefix: "remote-save-input").appendingPathComponent("stdin")
        try input.write(to: file)
        return try FileHandle(forReadingFrom: file)
    }

    private func setAttribute(_ name: String, _ value: String, on path: String) -> Bool {
        let descriptor = open(path, O_RDWR)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return ExtendedAttributes.set(name, Array(value.utf8), on: descriptor)
    }

    // MARK: - Reading

    /// A FIFO is refused before it is opened, which would never return.
    @Test func aReadRefusesAnythingButARegularFile() throws {
        let root = try scratch()
        let fifo = root + "/pipe"
        mkfifo(fifo, 0o600)
        let started = Date()
        #expect(try sh(RemoteDocumentIO.readScript, [fifo, "10"], in: root).status == 4)
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(try sh(RemoteDocumentIO.readScript, [root, "10"], in: root).status == 4)
        #expect(try sh(RemoteDocumentIO.readScript, [root + "/missing", "10"], in: root).status == 8)
        let file = root + "/a.txt"
        try Data("0123456789abc".utf8).write(to: URL(fileURLWithPath: file))
        let resolved = try #require(FileConfinement.resolved(file))
        let read = try sh(RemoteDocumentIO.readScript, [file, "11"], in: root)
        #expect(
            read.status == 0 && read.stdout == Data("wf\(resolved)\u{0}\u{0}0123456789a".utf8),
            "the flag, what the path is, no backup, the bytes: \(String(decoding: read.stdout, as: UTF8.self).debugDescription)"
        )
        #expect(try sh(RemoteDocumentIO.stateScript, [fifo], in: root).status == 4)
    }

    /// A read says what the path is: a regular file, or a link and where it
    /// leads, every link on the way resolved.
    @Test func aReadSaysWhatThePathIs() throws {
        let root = try scratch()
        try FileManager.default.createDirectory(atPath: root + "/real", withIntermediateDirectories: false)
        try Data("text\n".utf8).write(to: URL(fileURLWithPath: root + "/real/a.txt"))
        symlink("real/a.txt", root + "/link.txt")
        symlink("real", root + "/dir")
        let real = try #require(FileConfinement.resolved(root + "/real/a.txt"))
        func identity(_ path: String) throws -> String? {
            let read = try sh(RemoteDocumentIO.readScript, [path, "100"], in: root)
            return RemoteDocumentIO.parseRead(read.stdout, maxBytes: 99)?.identity
        }
        #expect(try identity(root + "/real/a.txt") == "f" + real)
        #expect(try identity(root + "/link.txt") == "l" + real)
        #expect(try identity(root + "/dir/a.txt") == "f" + real, "a directory link resolved too")
        #expect(RemoteDocumentIO.parseRead(Data("w-\u{0}\u{0}x".utf8), maxBytes: 9)?.identity == nil)
    }

    @Test func anImageIsReadUpToTheImageCeiling() {
        #expect(FileDocument.remoteCeiling(for: "/srv/shot.PNG") == FileDocument.maxImageBytes)
        #expect(FileDocument.remoteCeiling(for: "/srv/notes.txt") == FileDocument.maxTextBytes)
    }

    // MARK: - Outside changes

    /// A dirty remote document asks the host now and then, and the bar
    /// offers Keep, Reload and Overwrite before any save.
    @Test func aDirtyRemoteDocumentNoticesAnOutsideChange() async throws {
        let destination = try #require(parseSSHArguments(["ssh", "-F", "/dev/null", "far"]))
        let document = FileDocument(path: "/srv/notes.txt", location: .remote(destination))
        let read = Data("read\n".utf8)
        document.apply(FileDocument.decode(path: document.path, data: read), fingerprint: nil)
        document.remoteBaseline = RemoteDocumentIO.checksum(read)
        let answers = Answers(.checksum("1 6"))
        document.remoteStateCheck = { _, _ in answers.next() }
        document.setText("mine\n")
        #expect(document.isDirty)

        document.reloadIfChangedOnDisk()
        try #require(await poll(timeout: 5) { document.changedOnDisk })
        #expect(!document.isDeletedOnDisk && answers.count == 1)
        document.keepChanges()
        #expect(!document.changedOnDisk && document.remoteAcknowledged == "1 6")

        document.reloadIfChangedOnDisk()
        #expect(answers.count == 1, "not asked again until the interval is up")
        document.remoteCheckedAt = Date().addingTimeInterval(-FileDocument.remoteCheckInterval)
        document.reloadIfChangedOnDisk()
        try #require(await poll(timeout: 5) { answers.count == 2 && document.remoteOutsideCheck == nil })
        #expect(!document.changedOnDisk, "the change kept over does not ask again")

        answers.set(.missing)
        document.remoteCheckedAt = nil
        document.reloadFromDiskIfClean()
        try #require(await poll(timeout: 5) { document.changedOnDisk })
        #expect(document.isDeletedOnDisk)
    }

    // MARK: - A save cut off

    /// A remote document read and edited, with the host stood in for by
    /// `writes` and `probes`, each answered in turn.
    private func editedRemoteDocument(
        writes: [RemoteDocumentIO.WriteOutcome], probes: [RemoteDocumentIO.Probe]
    ) throws -> (FileDocument, Host) {
        let destination = try #require(parseSSHArguments(["ssh", "-F", "/dev/null", "far"]))
        let document = FileDocument(path: "/srv/notes.txt", location: .remote(destination))
        let read = Data("read\n".utf8)
        document.apply(FileDocument.decode(path: document.path, data: read), fingerprint: nil)
        document.remoteBaseline = RemoteDocumentIO.checksum(read)
        document.remoteIdentity = "f/srv/real/notes.txt"
        let host = Host(writes: writes, probes: probes)
        document.remoteWriter = { _, request, _ in host.write(request) }
        document.remoteProbe = { _, _, _ in host.probe() }
        document.remoteSettleInterval = 0.01
        document.setText("mine\n")
        return (document, host)
    }

    /// The save carries what the read found the path to be, so the host
    /// holds it to that file.
    @Test func aRemoteSaveIsHeldToWhatWasRead() async throws {
        let (document, host) = try editedRemoteDocument(writes: [.written], probes: [])
        #expect(await document.saveAndWait())
        #expect(host.requests.map(\.identity) == ["f/srv/real/notes.txt"])
        #expect(host.requests.first?.expected == RemoteDocumentIO.checksum(Data("read\n".utf8)))
        #expect(host.probed == 0, "nothing cut off before: nothing to ask")
    }

    /// A save cut off — no answer in time — is waited for while its script
    /// holds the file's lock, and is a success once its bytes are found in
    /// the file.
    @Test func aSaveCutOffIsWaitedForAndFoundToHaveLanded() async throws {
        let mine = RemoteDocumentIO.checksum(Data("mine\n".utf8))
        let (document, host) = try editedRemoteDocument(
            writes: [.unsettled("The SSH command did not respond in time.")],
            probes: [.busy("/tmp/terminal-lock.1"), .busy("/tmp/terminal-lock.1"), .state(.checksum(mine))]
        )
        #expect(await document.saveAndWait())
        #expect(!document.isDirty && document.saveError == nil && document.remoteBaseline == mine)
        #expect(host.requests.count == 1 && host.probed == 3)
        #expect(document.remoteUnsettled == nil)
    }

    /// A save cut off that cannot be settled: the next save asks the host
    /// first, and is refused — nothing written beside it — while a save
    /// holds the lock; once the host says the earlier bytes landed, they
    /// are the baseline, not an outside change.
    @Test func aSaveAfterOneCutOffAsksTheHostFirst() async throws {
        let mine = RemoteDocumentIO.checksum(Data("mine\n".utf8))
        let (document, host) = try editedRemoteDocument(
            writes: [.unsettled("The SSH command did not respond in time."), .written],
            probes: [.state(.unknown), .busy("/tmp/terminal-lock.1"), .state(.checksum(mine))]
        )
        #expect(!(await document.saveAndWait()))
        #expect(document.remoteUnsettled == mine)
        #expect(document.saveError == FileDocument.remoteUnsettledMessage("The SSH command did not respond in time."))

        #expect(!(await document.saveAndWait()))
        #expect(host.requests.count == 1, "refused while a save holds the lock")
        #expect(document.saveError == FileDocument.remoteBusyMessage("/tmp/terminal-lock.1"))
        #expect(document.remoteUnsettled == mine, "still not known")

        document.setText("mine, and more\n")
        #expect(await document.saveAndWait())
        #expect(host.requests.count == 2 && host.requests.last?.expected == mine, "the earlier bytes are the baseline")
        #expect(document.remoteUnsettled == nil && !document.isDirty)
    }

    /// A save the host refuses because the path is not what was read: a
    /// conflict, with its own words, and Reload as the way on.
    @Test func aReplacedPathIsAConflict() async throws {
        let (document, _) = try editedRemoteDocument(writes: [.replaced], probes: [])
        #expect(!(await document.saveAndWait()))
        #expect(document.saveConflict && document.saveError == FileDocument.remoteReplacedMessage && document.isDirty)
    }

    private final class Host: @unchecked Sendable {
        private let lock = NSLock()
        private var writes: [RemoteDocumentIO.WriteOutcome]
        private var probes: [RemoteDocumentIO.Probe]
        private var asked: [RemoteDocumentIO.WriteRequest] = []
        private var probeCount = 0

        init(writes: [RemoteDocumentIO.WriteOutcome], probes: [RemoteDocumentIO.Probe]) {
            self.writes = writes
            self.probes = probes
        }

        func write(_ request: RemoteDocumentIO.WriteRequest) -> RemoteDocumentIO.WriteOutcome {
            lock.withLock {
                asked.append(request)
                return writes.isEmpty ? .failed("no more answers") : writes.removeFirst()
            }
        }

        func probe() -> RemoteDocumentIO.Probe {
            lock.withLock {
                probeCount += 1
                return probes.isEmpty ? .state(.unknown) : probes.removeFirst()
            }
        }

        var requests: [RemoteDocumentIO.WriteRequest] { lock.withLock { asked } }
        var probed: Int { lock.withLock { probeCount } }
    }

    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var answer: RemoteDocumentIO.State
        private var asked = 0
        init(_ answer: RemoteDocumentIO.State) { self.answer = answer }
        func next() -> RemoteDocumentIO.State { lock.withLock { asked += 1; return answer } }
        func set(_ value: RemoteDocumentIO.State) { lock.withLock { answer = value } }
        var count: Int { lock.withLock { asked } }
    }

    // MARK: - Renames

    /// A rename on this machine moves this machine's panes only.
    @Test func aLocalRenameLeavesTheSamePathOnAHostAlone() throws {
        let destination = try #require(parseSSHArguments(["ssh", "-F", "/dev/null", "far"]))
        let (workspace, _) = makeWorkspace()
        let local = try #require(workspace.openFile("/srv/app/config"))
        let remote = try #require(workspace.openFile(.remote(path: "/srv/app/config", destination: destination)))
        #expect(local !== remote)
        workspace.fileRenamed(from: "/srv/app/config", to: "/srv/app/config.old")
        #expect(local.path == "/srv/app/config.old")
        #expect(remote.path == "/srv/app/config", "the host's file is another file")
        workspace.fileRenamed(from: "/srv/app", to: "/srv/web", on: destination)
        #expect(remote.path == "/srv/web/config" && local.path == "/srv/app/config.old")
    }

    // MARK: - Support

    private func currentUmask() -> mode_t {
        let mask = umask(0o022)
        umask(mask)
        return mask
    }
}

private struct SaveTestFailure: Error {}
