//
//  FileDocument+Remote.swift
//  TerminalLinux
//
//  New on Linux: macOS reads a remote file (`FileTab.loadRemote`) but never
//  writes one back. The read is ported from there; the write, its conflict
//  check and the disconnected state are this port's.
//

import Foundation
import TerminalCore
import TerminalResources

/// Reading and writing a file on the host a terminal is connected to, over
/// Terminal's own multiplexed connection (`RemoteConnections`).
///
/// The rules a local save keeps (`FileWriter`), kept over ssh:
/// - **No silent overwrite.** What was read is remembered by its POSIX
///   `cksum` — computed here over the bytes that arrived, so it describes
///   exactly what the editor holds. A save has the host checksum its copy
///   again *after* the new bytes have arrived, in the same script and just
///   before they are put in place — so the window in which another program's
///   write can be lost is the few milliseconds between that `cksum` and the
///   rename, not the upload. A different answer stops with `saveConflict`,
///   and only the bar's Overwrite goes through; a file gone from the host
///   says so (`isDeletedOnDisk`). A conflict check on content rather than on
///   modification time also survives clocks that disagree between the two
///   machines. A dirty document also asks the host now and then whether the
///   file moved on (`checkRemoteOutsideChange`), so the bar can offer Keep,
///   Reload and Overwrite before any save, as for a local file.
/// - **The file that was read is the file written.** A read also says what
///   the path was — a regular file or a symlink — and where it led, every
///   link resolved (`Read.identity`). A save is held to that, Overwrite
///   included: a file replaced by a link, a link pointed elsewhere, or a
///   directory above it swapped for one is refused (`replaced`) before
///   anything is uploaded, whatever the bytes at the far end — a link to
///   another file holding the same text passes any checksum. The save then
///   works on the resolved path it was given, never on the link again.
/// - **One save of a file at a time.** Every save takes a lock first: a
///   directory made with `mkdir` in `$TMPDIR`, named from the SHA-256 of
///   the resolved path. A lock that is there means another save of that
///   file is running, or one was killed before it could let go: the save is
///   refused and names it (`busy`), and nothing here ever removes a lock it
///   did not make. A save the client gave up on — a timeout, a dropped
///   connection — may still be running on the host, so the document waits
///   for that lock to go, and asks again before its next save
///   (`settle`).
/// - **Nothing half-written.** The bytes go to a private temporary file on
///   the host first (`$TMPDIR`), and nothing of the real file is touched
///   until they have all arrived — the length is checked, so a connection
///   that drops mid-transfer leaves the file as it was. Then, as the local
///   writer decides:
///   - A file this user owns, with one link, in a directory this user can
///     write, is replaced by a rename within that directory: a copy made
///     with `cp -p --preserve=xattr` (mode, group, extended attributes
///     such as `user.*` and — where the host permits — owner and times) is
///     filled with the new bytes and renamed over the file, so every
///     reader sees the old file or the new one. The rename never forces
///     and never lands inside a directory (`mv -T`, see `writeScript`). A
///     copy whose mode, group or attributes came out different — a group
///     this user is not in, an attribute only root may set, a `cp` that
///     cannot carry attributes at all — is not used, and neither is a file
///     with an ACL (`ls` marks it `+`); as the local writer decides
///     (`FileWriter.carryMetadata`), such a file is written in place.
///   - Anything else — another owner, other hard links, those attributes, a
///     directory this user cannot write — is overwritten in place, which
///     keeps its owner, mode, links and attributes. The file is opened
///     first and the descriptor checked to be the file at the path (device
///     and inode); the write goes through that descriptor
///     (`/proc/$$/fd/4`), so a link put at the path later is never
///     followed. The old bytes are copied first, to a name derived from
///     the file's (`.<name>.terminal-backup` beside it, or in `$TMPDIR`
///     when the directory is not writable), and checked; a failed or
///     interrupted overwrite — a hang-up, an interrupt, a termination —
///     puts them back, from that very copy (its descriptor, `/proc/$$/fd/5`,
///     so another file put at its name is never copied in), and checks them
///     before anything is removed; if even that fails the copy stays. A
///     signal that arrives once the new bytes are all in the file finds
///     them there and ends the save as the success it was. Because its
///     name is derived from the file's, the next read of the file finds the
///     copy and the editor's bar names it (`remoteLeftoverBackup`), even
///     when the connection that made it was gone before it could say so.
///     Nothing removes it but the user.
///   - A symlink the host cannot resolve (no `readlink -f`) is not written
///     at all: where it leads would only be found by following it.
///   - A file that did not exist is never left half-written: it is made
///     under a short temporary name in its directory and renamed, and
///     where that cannot be done, a partial file the script made itself is
///     removed again only when it is still exactly what the script wrote.
///   What is not kept: the new bytes are not synced to the host's disk
///   before the rename, so a host that crashes right after a save may come
///   back with the old file (or, on a file system without ext4's
///   rename-over-file flush, an empty one); and the replacement gets the
///   SELinux label of its directory. On a host without `/proc` the
///   in-place write and the restore go through the path, checked a moment
///   before: a link put there in that moment would be followed.
/// - **No remote text as code.** The path is always an argument (`"$1"`),
///   never part of the script, and is only ever used in redirections and
///   after `--`; the scripts take no other input from the host.
///
/// Threading: the round trips run detached; results land on the main actor.
///
/// `package` only for what a document's save seams name (`FileDocument.remoteWriter`),
/// so another piece's tests can stand in for the host.
package nonisolated enum RemoteDocumentIO {
    /// One read: the bytes (at most one past the ceiling), whether this
    /// user may write the file — the host's own `test -w` — what the path
    /// was, and the copy an interrupted in-place save left of it, if one is
    /// there.
    struct Read: Sendable {
        var data: Data
        var isTruncated: Bool
        var isWritable: Bool
        var leftoverBackup: String? = nil
        /// What the path was when it was read: `f` for a regular file or
        /// `l` for a symlink, then the path with every link resolved. Nil
        /// when the host could not resolve a link — such a file is not
        /// written (`writeScript`'s status 3).
        var identity: String? = nil
    }

    package enum WriteOutcome: Equatable, Sendable {
        case written
        /// The host's copy is not the one that was read.
        case conflict
        /// The host's copy is gone.
        case deleted
        /// What the path is changed since it was read: a regular file became
        /// a link, a link went, or leads somewhere else now.
        case replaced
        /// Another save of the file holds its lock on the host, which is
        /// named.
        case busy(String)
        /// The command was cut off — no answer in time, the connection
        /// dropped — and may still be running on the host.
        case unsettled(String)
        /// ssh could not reach the host, or the write failed there.
        case failed(String)
    }

    /// What the host's copy is now, for noticing an outside change.
    package enum State: Equatable, Sendable {
        case checksum(String)
        case missing
        /// The host could not say: unreachable, unreadable, too slow.
        case unknown
    }

    /// What a save asks of the host's copy: see `writeScript`'s arguments.
    package struct WriteRequest: Equatable, Sendable {
        package var path: String
        /// The checksum the host's copy must have; nil writes regardless.
        package var expected: String?
        package var alsoAccepted: String? = nil
        package var acceptsDeletion = false
        /// `Read.identity` from the read the text came from; nil when there
        /// was none to hold the save to.
        package var identity: String? = nil
    }

    /// Before a save, or after one was cut off: whether a save of the file
    /// is running on the host (its lock, named), else what the file is now.
    package enum Probe: Equatable, Sendable {
        case busy(String)
        case state(State)
    }

    /// How long a save may take before it is given up: long enough for a
    /// 5 MiB file over a slow link, short enough that a wedged connection
    /// does not leave the bar saying "Saving…" for good.
    static let writeTimeout: TimeInterval = 60
    /// How long a read may take: a path that is a pipe by the time it is
    /// opened answers never.
    static let readTimeout: TimeInterval = 30
    /// How long the outside-change check may take.
    static let checkTimeout: TimeInterval = 10
    /// How long a save that was cut off is waited for to let go of its lock
    /// before the document stops waiting and says it may still be running.
    package static let settleTimeout: TimeInterval = 30

    // MARK: - Scripts

    /// What every script here shares, joined to the rest with `; `.
    /// `set -f`: a path is never a pattern, even where a command's output
    /// is split into words. `ino` names a file by device and inode without
    /// following a link at it, `fino` following one — GNU `stat`, then BSD
    /// `stat`, then only the inode `ls` prints; a file that is not there has
    /// no name. `nm` is what a path's lock and `$TMPDIR` backup are called:
    /// its SHA-256 where the host has a tool for one, else its `cksum`,
    /// which two paths can be made to share.
    static let helpers = """
        set -f; \
        ino() { stat -c %d:%i -- "$1" 2>/dev/null || stat -f %d:%i -- "$1" 2>/dev/null \
        || { set -- $(ls -di -- "$1" 2>/dev/null); [ -z "$1" ] || echo "i:$1"; }; }; \
        fino() { stat -L -c %d:%i -- "$1" 2>/dev/null || stat -L -f %d:%i -- "$1" 2>/dev/null \
        || { set -- $(ls -diL -- "$1" 2>/dev/null); [ -z "$1" ] || echo "i:$1"; }; }; \
        nm() { h=$(printf %s "$1" | { sha256sum || shasum -a 256 || sha256 || openssl dgst -sha256 -r; } 2>/dev/null); \
        h=${h%% *}; \
        if [ -z "$h" ] || [ -n "$(printf %s "$h" | tr -d 0-9a-f)" ]; then h=$(printf %s "$1" | cksum | tr " " -); fi; \
        printf %s "$h"; }
        """

    /// Reads `path`: a regular file only, tested before it is opened. A
    /// FIFO with no writer would block the open for good, and a device may
    /// never end. What remains is a race: a path replaced by a FIFO between
    /// the test and the open still blocks — until `readTimeout`, which ends
    /// the command and reports the host as not answering.
    ///
    /// After the flag byte it prints what the path is (`Read.identity`, or
    /// `-`), a NUL, the path of a copy an interrupted in-place save left
    /// (`writeScript`'s two derived names, tried in its order, and only a
    /// regular file of this user's) or nothing, then a NUL — which no path
    /// holds — then the bytes.
    static let readScript = """
        [ -e "$1" ] || exit 8; \
        [ -f "$1" ] || exit 4; \
        { command exec 3< "$1"; } 2>/dev/null || exit 3; \
        if [ -w "$1" ]; then printf w; else printf r; fi
        """ + "; " + helpers + "; " + """
        kd=f; [ -L "$1" ] && kd=l; r=$(readlink -f -- "$1" 2>/dev/null); \
        if [ -n "$r" ]; then is=$kd$r; t=$r; elif [ "$kd" = f ]; then is=f$1; t=$1; else is=-; t=$1; fi; \
        printf "%s\\000" "$is"; \
        d=${t%/*}; [ -n "$d" ] || d=/; b=${t##*/}; \
        k=$d/.$b.terminal-backup; \
        [ -f "$k" ] && [ -O "$k" ] || k=${TMPDIR:-/tmp}/terminal-backup.$(id -u).$(nm "$t"); \
        [ -f "$k" ] && [ -O "$k" ] || k=; \
        printf "%s\\000" "$k"; \
        head -c "$2" <&3
        """

    /// Room for the identity's or the leftover backup's path and its NUL
    /// in a read's output; the identity has its kind in front.
    private static let backupFieldBytes = 4097
    private static let identityFieldBytes = 4098

    static func read(path: String, on destination: RemoteShellDestination, maxBytes: Int) -> Result<Read, RemoteFileService.Failure> {
        // The flag byte first, then the two fields, then the bytes. The
        // file is opened once, on descriptor 3, so the bytes and the flag
        // describe the same file even if it is replaced meanwhile.
        let result = RemoteFileService.execute(
            script: readScript, arguments: [path, String(maxBytes + 1)],
            maxBytes: maxBytes + 2 + identityFieldBytes + backupFieldBytes,
            timeout: readTimeout, on: destination
        )
        switch result.status {
        case 0:
            guard let parsed = parseRead(result.stdout, maxBytes: maxBytes) else {
                return .failure(.pathUnavailable(couldNotRead))
            }
            return .success(parsed)
        case 255, -1, RemoteFileService.timedOutStatus, RemoteFileService.tooMuchOutputStatus,
             RemoteFileService.unframedStatus:
            return .failure(.unreachable(message(result.stderr) ?? RemoteFileService.unreachableMessage))
        // Not there, or not a regular file: the local reader's words.
        case 4, 8:
            return .failure(.pathUnavailable(couldNotRead))
        default:
            return .failure(.pathUnavailable(message(result.stderr) ?? couldNotRead))
        }
    }

    /// `readScript`'s output taken apart: the flag, the identity and the
    /// backup field each up to its NUL, the bytes. Nil when it is not that
    /// shape.
    static func parseRead(_ output: Data, maxBytes: Int) -> Read? {
        guard let flag = output.first, flag == UInt8(ascii: "w") || flag == UInt8(ascii: "r") else { return nil }
        var rest = output.dropFirst()
        guard let identityEnd = rest.firstIndex(of: 0), identityEnd - rest.startIndex < identityFieldBytes else { return nil }
        let identity = String(decoding: rest[rest.startIndex..<identityEnd], as: UTF8.self)
        rest = rest[(identityEnd + 1)...]
        guard let end = rest.firstIndex(of: 0), end - rest.startIndex < backupFieldBytes else { return nil }
        let backup = String(decoding: rest[rest.startIndex..<end], as: UTF8.self)
        let data = rest[(end + 1)...]
        // Only ever handed back to the host as an argument; a field that is
        // not a kind and an absolute path holds the save to nothing it can
        // pass, which refuses it rather than writing blind.
        let known = (identity.hasPrefix("f/") || identity.hasPrefix("l/")) ? identity : nil
        return Read(
            data: Data(data.prefix(maxBytes)), isTruncated: data.count > maxBytes,
            isWritable: flag == UInt8(ascii: "w"),
            // The host's text, shown in the bar: made safe like any message.
            leftoverBackup: backup.isEmpty ? nil : RemoteFileService.sanitized(backup, maxLines: 1),
            identity: known
        )
    }

    /// Writes stdin over `$1`; see the type's comment for how. `$2` is the
    /// length that must arrive; `$3` the checksum the host's copy must have,
    /// or `-` to write regardless (Overwrite); `$4` a second checksum that
    /// is also accepted — an outside change the user chose to keep their
    /// edits over — `gone` when that change was the file being deleted, or
    /// `-`. A checksum is two numbers, so it is never `-` or `gone`. `$5`
    /// is what the read found the path to be (`Read.identity`), or `-` for
    /// nothing to hold it to.
    ///
    /// Exit status: 0 written; 3 not a file that can be written — or a link
    /// the host cannot resolve; 5 the write failed and the file is as it
    /// was (a file that was not there still is not); 6 the bytes did not
    /// all arrive; 7 the host's copy changed — its bytes, or what the path
    /// is: a directory, a link, another file or something else where the
    /// file was, noticed at the last moment; 8 it is gone; 9 an in-place
    /// write failed part-way and the old bytes could not be put back — they
    /// are in the file stderr names last; 10 a copy an earlier interrupted
    /// save left is still there, named last on stderr, and nothing was
    /// written; 11 a new file could not be finished and what is at its path
    /// is no longer only this script's to remove — stderr names it; 12 the
    /// path became a directory just as the new file was renamed, on a host
    /// whose `mv` cannot refuse that (no `-T`): the new bytes are inside
    /// it, at the path stderr names; 13 the path is no longer what `$5`
    /// says — a file replaced by a link, a link gone or pointed elsewhere,
    /// a directory above it swapped — and nothing was written; 14 another
    /// save of the file holds its lock, named last on stderr, and nothing
    /// was written.
    ///
    /// What each stage guarantees, also when the connection drops there.
    /// A dropped connection reaches the script as a hang-up, or as a write
    /// to its closed output failing (`PIPE`) — or not at all: a command run
    /// without a terminal usually finishes on its own, unheard. SIGKILL
    /// cannot be caught; that row is the backup's reason to be findable.
    ///
    /// | Stage | Guarantee |
    /// |---|---|
    /// | resolve, `exit 3`, `exit 13` | Nothing written. Every link resolved once (`readlink -f`), and the result held to `$5`; from here on the script works on that resolved path `$t`, checked again before it is replaced or written. |
    /// | lock, `exit 14` | `mkdir` of the lock in `$TMPDIR`, which fails when it is there: nothing written, the lock left alone. Removed with `rmdir` on every exit after, while it is still the one made — a hang-up, interrupt, termination or `PIPE` before the in-place install's own trap included, which also removes what the run made so far (`early`). Killed outright: the lock stays, and the next save names it. |
    /// | upload into `$s` | Only the private `$TMPDIR` file; a short upload is removed (6). Killed: `$s` may leak. |
    /// | branch choice, staging `$new` | `$new` is a fresh `mktemp` name beside the file, short when the long one is too long; the target is untouched. Killed: `$new` may leak. |
    /// | carrying metadata | `cp -p --preserve=xattr` must succeed and mode, group and (with `getfattr`) attributes must match, or the file goes in place. |
    /// | checksum, last look | `check` compares the bytes; then a directory, link, other file (device and inode) or other non-file at `$t` is a conflict (7). |
    /// | rename | `mv -T` (GNU) renames over a regular file or nothing, and refuses a directory (7). Without `-T` a directory that appears between the last look and the rename takes the file inside it, reported as 12. Dropped after the rename: the new file is whole, the client just never hears so. |
    /// | in-place open | `$t` opened on descriptor 4 and the descriptor checked to be the file at the path; everything after reads and writes through it. A link or another file there is a conflict (7). |
    /// | in-place backup | Before any byte of the file changes: a `mktemp` copy, compared with `cmp`, hard-linked to the derived name (`ln` never replaces), that name checked to be the copy and opened on descriptor 5. A copy already at that name stops the save (10); the derived link of a copy that fails its check is removed again. |
    /// | in-place install | The path checked once more to be the file opened, then the bytes written through the descriptor. Hang-up, interrupt, termination, `PIPE` or any exit: the trap finds the new bytes in the file — a save that was complete — or puts the backup back from its descriptor, compares it, and only then removes it and `$s` (5); a failed restore keeps the backup and names it (9). Killed outright: the file may be partial, and the backup sits at its derived name, which the next read reports. |
    /// | in-place creation | A file that was not there is made exclusively (`set -C`); on failure it is removed only while it is the inode made and holds a prefix of the upload (5), else named (11). |
    ///
    /// What it removes: `$s`, `$new` and the backup's `mktemp` name, all
    /// made by `mktemp` in this run; the derived backup name only when its
    /// inode is the copy this run made — once the file is verified, or when
    /// the copy failed its check; a new file's path only as the creation
    /// row says; and the lock directory it made, with `rmdir`. One `rm --`
    /// or `rmdir --` per name, never forced, never recursive. Nothing in it
    /// starts with `!` followed by anything but a space or `=`, which csh
    /// would expand, and it has no single quote.
    static let writeScript = helpers + "; " + """
        f=$1; length=$2; expected=$3; also=$4; was=${5:--}; \
        kd=f; [ -L "$f" ] && kd=l; r=$(readlink -f -- "$f" 2>/dev/null); \
        if [ -z "$r" ]; then [ "$kd" = f ] || exit 3; r=$f; fi; t=$r; \
        if [ "$was" != - ]; then \
        if [ -e "$f" ] || [ -L "$f" ]; then [ "$kd$r" = "$was" ] || exit 13; \
        else case "$was" in f*) [ "f$r" = "$was" ] || exit 13;; esac; fi; \
        fi; \
        if [ -e "$t" ] && { [ -d "$t" ] || [ ! -f "$t" ]; }; then exit 3; fi; \
        existed=; tid=; \
        if [ -e "$t" ]; then existed=1; tid=$(ino "$t"); [ -n "$tid" ] || exit 5; fi; \
        d=${t%/*}; [ -n "$d" ] || d=/; b=${t##*/}; \
        bk=$d/.$b.terminal-backup; \
        bt=${TMPDIR:-/tmp}/terminal-backup.$(id -u).$(nm "$t"); \
        lk=${TMPDIR:-/tmp}/terminal-lock.$(id -u).$(nm "$t"); lkid=; \
        out() { if [ -n "$lkid" ] && [ "$(ino "$lk")" = "$lkid" ]; then rmdir -- "$lk" 2>/dev/null; fi; exit "$1"; }; \
        s=; new=; bak=; bakid=; created=; newid=; \
        dropbak() { [ -z "$bak" ] || { [ "$(ino "$bak")" = "$bakid" ] && rm -- "$bak"; }; }; \
        dropnew() { \
        { [ -n "$created" ] && [ -n "$newid" ] && [ "$(ino "$t")" = "$newid" ]; } || return 1; \
        set -- $(wc -c < "$t"); \
        head -c "$1" -- "$s" | cmp -s - "$t" && rm -- "$t"; \
        }; \
        early() { \
        trap "" HUP INT TERM PIPE; \
        [ -z "$new" ] || [ ! -e "$new" ] || rm -- "$new"; dropbak; dropnew; \
        [ -z "$s" ] || [ ! -e "$s" ] || rm -- "$s"; out 5; \
        }; \
        trap early HUP INT TERM PIPE; \
        if mkdir -m 700 -- "$lk" 2>/dev/null; then \
        lkid=$(ino "$lk"); [ -n "$lkid" ] || { rmdir -- "$lk"; exit 5; }; \
        elif [ -e "$lk" ] || [ -L "$lk" ]; then printf "\\n%s" "$lk" >&2; exit 14; \
        else exit 5; fi; \
        src=$t; \
        check() { \
        if [ -e "$t" ]; then \
        [ "$expected" = - ] && return 0; \
        set -- $(cksum < "$src"); \
        [ "$1 $2" = "$expected" ] || [ "$1 $2" = "$also" ] || return 7; \
        else \
        [ "$expected" = - ] || [ "$also" = gone ] || return 8; \
        fi; \
        return 0; \
        }; \
        s=$(mktemp "${TMPDIR:-/tmp}/terminal-save.XXXXXX") || out 5; \
        if ! cat > "$s"; then rm -- "$s"; out 5; fi; \
        n=$(wc -c < "$s" | tr -d " "); \
        if [ "$n" != "$length" ]; then rm -- "$s"; out 6; fi; \
        inplace=; [ -w "$d" ] || inplace=1; \
        if [ -z "$inplace" ] && [ -n "$existed" ]; then \
        set -- $(ls -ldn -- "$t"); \
        case "$1" in ?????????? | ??????????.) ;; *) inplace=1;; esac; \
        [ "$2" = 1 ] || inplace=1; \
        [ -O "$t" ] || inplace=1; \
        fi; \
        new=; \
        if [ -z "$inplace" ]; then \
        new=$(mktemp "$d/.$b.XXXXXX" 2>/dev/null) || new=$(mktemp "$d/.terminal-save.XXXXXX" 2>/dev/null) || inplace=1; \
        fi; \
        attrs() { getfattr -d -m - -e hex --absolute-names -- "$1" 2>/dev/null | sed -e 1d -e "/^security[.]selinux=/d"; }; \
        if [ -z "$inplace" ]; then \
        if [ -n "$existed" ]; then \
        set -- $(ls -ldn -- "$t"); mode=$1; group=$4; \
        if cp -p --preserve=xattr -- "$t" "$new" 2>/dev/null; then :; \
        elif command -v getfattr > /dev/null 2>&1 && [ -z "$(attrs "$t")" ] && cp -p -- "$t" "$new" 2>/dev/null; then :; \
        else inplace=1; fi; \
        set -- $(ls -ldn -- "$new"); \
        [ "$1" = "$mode" ] && [ "$4" = "$group" ] || inplace=1; \
        if [ -z "$inplace" ] && command -v getfattr > /dev/null 2>&1; then [ "$(attrs "$t")" = "$(attrs "$new")" ] || inplace=1; fi; \
        else \
        chmod "$(printf %o $(( 0666 & ~0$(umask) )))" "$new" || inplace=1; \
        fi; \
        if [ -n "$inplace" ]; then rm -- "$new"; new=; fi; \
        fi; \
        if [ -z "$inplace" ]; then \
        if ! cat -- "$s" > "$new" || ! cmp -s -- "$s" "$new"; then \
        rm -- "$new"; rm -- "$s"; out 5; \
        fi; \
        check || { c=$?; rm -- "$new"; rm -- "$s"; out $c; }; \
        if [ -L "$t" ] || [ -d "$t" ] || { [ -e "$t" ] && [ ! -f "$t" ]; } \
        || { [ -n "$existed" ] && [ "$(ino "$t")" != "$tid" ]; } || { [ -z "$existed" ] && [ -e "$t" ]; }; then \
        rm -- "$new"; rm -- "$s"; out 7; \
        fi; \
        mvT=; case "$(mv --help 2>&1 < /dev/null)" in *--no-target-directory*) mvT=1;; esac; \
        if [ -n "$mvT" ]; then mv -T -- "$new" "$t" < /dev/null; else mv -- "$new" "$t" < /dev/null; fi; \
        m=$?; \
        if [ -d "$t" ]; then \
        if [ -e "$new" ]; then rm -- "$new"; rm -- "$s"; out 7; fi; \
        rm -- "$s"; printf "\\n%s" "$t/${new##*/}" >&2; out 12; \
        fi; \
        if [ "$m" != 0 ]; then [ -e "$new" ] && rm -- "$new"; rm -- "$s"; out 5; fi; \
        rm -- "$s"; out 0; \
        fi; \
        pfd=; [ -d "/proc/$$/fd" ] && pfd=/proc/$$/fd; \
        w=$t; bsrc=; ok=; \
        opent() { \
        { command exec 4< "$t"; } 2>/dev/null || return 1; \
        [ -z "$pfd" ] || { w=$pfd/4; src=$pfd/4; }; \
        [ -n "$1" ] && [ "$(fino "$src")" = "$1" ]; \
        }; \
        backup() { \
        bw=$(mktemp "$1/.terminal-backup.XXXXXX" 2>/dev/null) || return 1; bwid=$(ino "$bw"); \
        if [ -n "$bwid" ] && cat -- "$src" > "$bw" && cmp -s -- "$src" "$bw" && ln -- "$bw" "$2" 2>/dev/null; then \
        bsrc=$2; [ -z "$pfd" ] || { { command exec 5< "$2"; } 2>/dev/null && bsrc=$pfd/5; }; \
        if [ "$(ino "$2")" = "$bwid" ] && [ "$(fino "$bsrc")" = "$bwid" ]; then \
        [ "$(ino "$bw")" = "$bwid" ] && rm -- "$bw"; bak=$2; bakid=$bwid; return 0; \
        fi; \
        [ "$2" -ef "$bw" ] && rm -- "$2"; \
        fi; \
        [ "$(ino "$bw")" = "$bwid" ] && rm -- "$bw"; return 1; \
        }; \
        if [ -n "$existed" ]; then \
        for k in "$bk" "$bt"; do \
        if [ -f "$k" ] && [ -O "$k" ]; then rm -- "$s"; printf "\\n%s" "$k" >&2; out 10; fi; \
        done; \
        if [ -L "$t" ] || ! opent "$tid"; then rm -- "$s"; [ -L "$t" ] || [ ! -e "$t" ] || [ -r "$t" ] || out 5; out 7; fi; \
        { [ -w "$d" ] && backup "$d" "$bk"; } || backup "${TMPDIR:-/tmp}" "$bt" || { rm -- "$s"; out 5; }; \
        fi; \
        check || { c=$?; dropbak; rm -- "$s"; out $c; }; \
        want=$tid; \
        if [ -z "$existed" ]; then \
        if [ -L "$t" ]; then rm -- "$s"; out 3; fi; \
        if [ -e "$t" ]; then rm -- "$s"; out 7; fi; \
        if ! ( set -C; : > "$t" ) 2>/dev/null; then rm -- "$s"; [ -e "$t" ] && out 7; out 5; fi; \
        created=1; newid=$(ino "$t"); want=$newid; \
        fi; \
        if [ -L "$t" ] || [ -z "$want" ] || [ "$(ino "$t")" != "$want" ] || { [ -n "$created" ] && ! opent "$newid"; }; then \
        if [ -n "$created" ]; then if dropnew; then rm -- "$s"; out 7; fi; rm -- "$s"; printf "\\n%s" "$t" >&2; out 11; fi; \
        dropbak; rm -- "$s"; out 7; \
        fi; \
        restore() { [ -n "$bak" ] && [ "$(fino "$bsrc")" = "$bakid" ] && cat -- "$bsrc" > "$w" && cmp -s -- "$bsrc" "$w"; }; \
        undo() { \
        trap "" HUP INT TERM PIPE; trap - EXIT; \
        if [ -n "$ok" ] || cmp -s -- "$s" "$w"; then dropbak; rm -- "$s"; out 0; fi; \
        if [ -n "$bak" ]; then \
        if restore; then dropbak; rm -- "$s"; out 5; fi; \
        rm -- "$s"; printf "\\n%s" "$bak" >&2; out 9; \
        fi; \
        if dropnew; then rm -- "$s"; out 5; fi; \
        rm -- "$s"; printf "\\n%s" "$t" >&2; out 11; \
        }; \
        trap undo HUP INT TERM PIPE EXIT; \
        if cat -- "$s" > "$w" && cmp -s -- "$s" "$w"; then ok=1; fi; \
        undo
        """

    /// Writes `data` as `request` says, unless the host's copy no longer has
    /// the checksum it expects (or the one it also accepts); see
    /// `writeScript`.
    static func write(_ data: Data, _ request: WriteRequest, on destination: RemoteShellDestination) -> WriteOutcome {
        let also = request.acceptsDeletion ? "gone" : (request.alsoAccepted ?? "-")
        let result = RemoteFileService.execute(
            script: writeScript,
            arguments: [request.path, String(data.count), request.expected ?? "-", also, request.identity ?? "-"],
            maxBytes: 4096, input: data, timeout: writeTimeout, on: destination
        )
        return outcome(status: result.status, stderr: result.stderr)
    }

    /// What the write script's exit status means; see `writeScript`.
    static func outcome(status: Int32, stderr: String) -> WriteOutcome {
        switch status {
        case 0: return .written
        case 7: return .conflict
        case 8: return .deleted
        case 13: return .replaced
        case 14: return .busy(message(stderr) ?? "")
        // Cut off where the script may already have started — no answer in
        // time, ssh's own failure (which is also a connection dropping
        // half-way), output past its bound: it may be running still.
        case 255, RemoteFileService.timedOutStatus, RemoteFileService.tooMuchOutputStatus:
            return .unsettled(message(stderr) ?? RemoteFileService.unreachableMessage)
        // ssh never started, or the host's shell never ran the script.
        case -1, RemoteFileService.unframedStatus:
            return .failed(message(stderr) ?? RemoteFileService.unreachableMessage)
        case 9:
            let backup = message(stderr) ?? ""
            return .failed(AppLocalization.string(
                "The remote host couldn’t finish writing the file. Its previous contents are saved on the host in \(backup).",
                comment: "Save error for a file on a remote host when an in-place write failed part-way and the original could not be put back. The placeholder is a path on that host."
            ))
        case 10:
            return .failed(FileDocument.leftoverBackupMessage(message(stderr) ?? ""))
        case 11:
            let path = message(stderr) ?? ""
            return .failed(AppLocalization.string(
                "The remote host couldn’t finish creating the file, and something else changed it meanwhile, so Terminal left it at \(path).",
                comment: "Save error for a new file on a remote host whose write failed part-way and which another program touched before it could be removed. The placeholder is a path on that host."
            ))
        case 12:
            let path = message(stderr) ?? ""
            return .failed(AppLocalization.string(
                "The file’s path became a folder on the remote host while saving. The new contents are in \(path).",
                comment: "Save error for a file on a remote host when a folder appeared at its path at the last moment and the new contents were moved inside it. The placeholder is a path on that host."
            ))
        default:
            return .failed(message(stderr) ?? AppLocalization.string("The remote host couldn’t write the file."))
        }
    }

    /// Whether a save of `$1` holds its lock — 14, the lock named last on
    /// stderr — else the host copy's `cksum`, 8 when it is gone, 4 when it
    /// is not a regular file. `$2` is `Read.identity` or `-`, so the lock
    /// is looked for under the name the save took it by.
    static let probeScript = helpers + "; " + """
        f=$1; was=${2:--}; \
        r=$(readlink -f -- "$f" 2>/dev/null); [ -n "$r" ] || r=$f; t=$r; \
        [ "$was" = - ] || t=${was#?}; \
        lk=${TMPDIR:-/tmp}/terminal-lock.$(id -u).$(nm "$t"); \
        if [ -e "$lk" ] || [ -L "$lk" ]; then printf "\\n%s" "$lk" >&2; exit 14; fi; \
        [ -e "$t" ] || exit 8; \
        [ -f "$t" ] || exit 4; \
        cksum < "$t"
        """

    static func probe(path: String, identity: String?, on destination: RemoteShellDestination) -> Probe {
        let result = RemoteFileService.execute(
            script: probeScript, arguments: [path, identity ?? "-"], maxBytes: 256, timeout: checkTimeout,
            on: destination
        )
        if result.status == 14 { return .busy(message(result.stderr) ?? "") }
        return .state(state(status: result.status, stdout: result.stdout))
    }

    /// Asks the host, every `interval` and for at most `timeout`, whether
    /// the save that was cut off still holds the file's lock; once it has
    /// let go, whether the file now holds `written` — the bytes that save
    /// carried, which then did land. Still held when the time is up, or no
    /// answer: `unsettled` again, and the next save asks first.
    static func settle(
        _ message: String, written: String, path: String, identity: String?, on destination: RemoteShellDestination,
        probe: (String, String?, RemoteShellDestination) -> Probe, interval: TimeInterval, timeout: TimeInterval
    ) -> WriteOutcome {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            switch probe(path, identity, destination) {
            case .busy:
                guard Date() < deadline else { return .unsettled(message) }
                Thread.sleep(forTimeInterval: interval)
            case .state(.checksum(let now)) where now == written:
                return .written
            case .state(.unknown):
                return .unsettled(message)
            case .state:
                return .failed(message)
            }
        }
    }

    /// Prints the host copy's `cksum`; 8 when it is gone, 4 when it is not a
    /// regular file — tested first, so a FIFO is never read.
    static let stateScript = """
        [ -e "$1" ] || exit 8; \
        [ -f "$1" ] || exit 4; \
        cksum < "$1"
        """

    /// The host copy's checksum now, bounded by `checkTimeout`.
    static func state(of path: String, on destination: RemoteShellDestination) -> State {
        let result = RemoteFileService.execute(
            script: stateScript, arguments: [path], maxBytes: 256, timeout: checkTimeout, on: destination
        )
        return state(status: result.status, stdout: result.stdout)
    }

    private static func state(status: Int32, stdout: Data) -> State {
        switch status {
        case 0:
            let fields = String(decoding: stdout, as: UTF8.self).split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, UInt32(fields[0]) != nil, Int(fields[1]) != nil else { return .unknown }
            return .checksum("\(fields[0]) \(fields[1])")
        case 8: return .missing
        default: return .unknown
        }
    }

    private static var couldNotRead: String { AppLocalization.string("Could not read file") }


    /// The last line of what the far side said, made safe to show: no
    /// control characters, one line, bounded.
    private static func message(_ stderr: String) -> String? {
        let text = RemoteFileService.sanitized(stderr, maxLines: 20)
        guard let last = text.split(separator: "\n").last.map(String.init), !last.isEmpty else { return nil }
        return last.count > 200 ? String(last.prefix(200)) + "…" : last
    }

    // MARK: - cksum

    /// What POSIX `cksum` prints for `data` read from standard input: the
    /// CRC and the length, separated by a space.
    static func checksum(_ data: Data) -> String {
        var crc: UInt32 = 0
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for byte in bytes {
                crc = (crc << 8) ^ crcTable[Int(((crc >> 24) ^ UInt32(byte)) & 0xFF)]
            }
        }
        // The length follows the data, least significant byte first, with
        // no trailing zero bytes.
        var length = data.count
        while length > 0 {
            crc = (crc << 8) ^ crcTable[Int(((crc >> 24) ^ UInt32(length & 0xFF)) & 0xFF)]
            length >>= 8
        }
        return "\(~crc) \(data.count)"
    }

    /// CRC-32 with POSIX's polynomial, most significant bit first.
    private static let crcTable: [UInt32] = (0..<256).map { index in
        var value = UInt32(index) << 24
        for _ in 0..<8 {
            value = value & 0x8000_0000 != 0 ? (value << 1) ^ 0x04C1_1DB7 : value << 1
        }
        return value
    }
}

extension FileDocument {
    /// Fetches the file over the terminal's ssh connection, guarded like a
    /// local reload: a round trip is slower than a disk read by orders of
    /// magnitude, so the tab is likelier to be renamed, edited or saved
    /// meanwhile, and any of those wins.
    func loadFromRemote(_ remote: RemoteShellDestination) {
        reloadTask?.cancel()
        reloadGeneration &+= 1
        let generation = reloadGeneration
        let expectedPath = path
        let ceiling = Self.remoteCeiling(for: expectedPath)

        reloadTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                RemoteDocumentIO.read(path: expectedPath, on: remote, maxBytes: ceiling)
            }.value
            guard !Task.isCancelled, let self, reloadGeneration == generation, path == expectedPath,
                  !isDirty, !isSaving, !isDisconnected else { return }
            var loaded: LoadedFile
            switch result {
            case .success(let read) where read.isTruncated:
                loaded = .unavailable(AppLocalization.string("File is too large to open"))
                remoteBaseline = nil
                remoteIdentity = nil
                remoteLeftoverBackup = read.leftoverBackup
            case .success(let read):
                loaded = Self.decode(path: expectedPath, data: read.data)
                loaded.isWritable = read.isWritable
                remoteBaseline = RemoteDocumentIO.checksum(read.data)
                // What the path was as these bytes were read: the next save
                // is held to it, so a link put there since is not written
                // through.
                remoteIdentity = read.identity
                // Every read says afresh: gone once the user removed it.
                remoteLeftoverBackup = read.leftoverBackup
            case .failure(.unreachable(let message)), .failure(.pathUnavailable(let message)):
                loaded = .unavailable(message)
                remoteBaseline = nil
                remoteIdentity = nil
            }
            // Only text is ever written back.
            if loaded.content != .text { loaded.isWritable = false }
            apply(loaded, fingerprint: nil)
        }
    }

    /// Takes `data` as a read of the file over ssh would — for a check in
    /// another piece, which has no host to read from (`remoteWriter` stands
    /// in for the write). The app never calls it.
    package func applyRemoteRead(_ data: Data, identity: String? = nil) {
        remoteBaseline = RemoteDocumentIO.checksum(data)
        remoteIdentity = identity
        apply(Self.decode(path: path, data: data), fingerprint: nil)
    }

    /// The local reader's ceilings (`read(path:)`): an image may be larger
    /// than text.
    nonisolated static func remoteCeiling(for path: String) -> Int {
        imageExtensions.contains((path as NSString).pathExtension.lowercased()) ? maxImageBytes : maxTextBytes
    }

    /// What one save over ssh came to, with what the probe before it found
    /// — the bytes of a save cut off earlier had landed after all — and the
    /// checksum of a save that may still be running on the host now.
    private struct RemoteSaveResult: Sendable {
        var outcome: RemoteDocumentIO.WriteOutcome
        var landedEarlier: String? = nil
        var unsettled: String?
    }

    /// Starts writing the text back over ssh. The document stays editable
    /// meanwhile; what lands is the text as it was when the save began, and
    /// anything typed since leaves it dirty again.
    ///
    /// A save cut off before — no answer in time, the connection dropped —
    /// may still be running on the host (`remoteUnsettled`). So this one
    /// asks the host first: while that save holds the file's lock, this one
    /// is refused rather than run beside it, where one script's trap could
    /// put old bytes back over the other's finished write; and when the
    /// earlier bytes turn out to have landed, they are this save's baseline,
    /// not an outside change. A save that is cut off itself waits, up to
    /// `RemoteDocumentIO.settleTimeout`, for its script to let go of the
    /// lock, and is a success when its bytes are then in the file.
    func startRemoteSave(to destination: RemoteShellDestination, overwritingExternalChanges: Bool) {
        guard !isSaving else { return }
        guard !isDisconnected else {
            recordSaveFailure(Self.connectionLostMessage(host: destination.host), conflict: false)
            return
        }
        guard isWritable else {
            recordSaveFailure(AppLocalization.string("This file is read-only."), conflict: false)
            return
        }
        invalidateReload()
        cancelRemoteOutsideCheck()
        let written = text
        let data = format.encode(written)
        let expected = overwritingExternalChanges ? nil : remoteBaseline
        // A file read without a checksum — too large, or never read — is
        // never written over blind.
        guard expected != nil || overwritingExternalChanges else {
            recordSaveFailure(AppLocalization.string("This file changed on disk since you opened it."), conflict: true)
            return
        }
        // An outside change the user chose Keep over is written over
        // without asking again; a newer one asks.
        let request = RemoteDocumentIO.WriteRequest(
            path: path, expected: expected, alsoAccepted: remoteAcknowledged,
            acceptsDeletion: remoteAcknowledgedDeletion, identity: remoteIdentity
        )
        let target = path
        let unsettled = remoteUnsettled
        let sum = RemoteDocumentIO.checksum(data)
        let (writer, probe, interval) = (remoteWriter, remoteProbe, remoteSettleInterval)
        isSaving = true
        saveTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> RemoteSaveResult in
                var request = request
                var landed: String?
                if let unsettled {
                    switch probe(request.path, request.identity, destination) {
                    // Still running, or no answer: still not known, and
                    // nothing is written beside it.
                    case .busy(let lock):
                        return RemoteSaveResult(outcome: .busy(lock), unsettled: unsettled)
                    case .state(.unknown):
                        return RemoteSaveResult(
                            outcome: .failed(RemoteFileService.unreachableMessage), unsettled: unsettled
                        )
                    case .state(.checksum(let now)) where now == unsettled:
                        // The earlier save's bytes are there: the user's own.
                        landed = now
                        if request.expected != nil { request.expected = now }
                    case .state:
                        break
                    }
                }
                var outcome = writer(data, request, destination)
                if case .unsettled(let message) = outcome {
                    outcome = RemoteDocumentIO.settle(
                        message, written: sum, path: request.path, identity: request.identity, on: destination,
                        probe: probe, interval: interval, timeout: RemoteDocumentIO.settleTimeout
                    )
                }
                if case .unsettled = outcome {
                    return RemoteSaveResult(outcome: outcome, landedEarlier: landed, unsettled: sum)
                }
                return RemoteSaveResult(outcome: outcome, landedEarlier: landed, unsettled: nil)
            }.value
            guard let self else { return false }
            isSaving = false
            saveTask = nil
            // Renamed meanwhile: the bytes went to the old name, which is
            // still what the host has; the new name has not been written.
            guard path == target else { return false }
            if let landed = result.landedEarlier { remoteBaseline = landed }
            remoteUnsettled = result.unsettled
            switch result.outcome {
            case .written:
                remoteBaseline = sum
                recordWritten(written)
                return true
            case .conflict:
                recordSaveFailure(AppLocalization.string("This file changed on disk since you opened it."), conflict: true)
                return false
            case .deleted:
                // As a local save says it: the next save must not quietly
                // recreate what another program removed.
                recordSaveFailure(
                    AppLocalization.string("This file was deleted on disk since you opened it."),
                    conflict: true, deleted: true
                )
                return false
            case .replaced:
                recordSaveFailure(Self.remoteReplacedMessage, conflict: true)
                return false
            case .busy(let lock):
                recordSaveFailure(Self.remoteBusyMessage(lock), conflict: false)
                return false
            case .unsettled(let message):
                recordSaveFailure(Self.remoteUnsettledMessage(message), conflict: false)
                return false
            case .failed(let message):
                recordSaveFailure(message, conflict: false)
                return false
            }
        }
    }

    /// How often a dirty remote document asks the host whether its copy
    /// moved on — far less often than a local file is `stat`ed, since each
    /// time is an ssh round trip.
    static let remoteCheckInterval: TimeInterval = 15

    /// For a dirty remote document: asks the host for its copy's checksum
    /// and, when it is neither what was read nor a change already kept,
    /// raises the changed-on-disk bar — Keep, Reload, Overwrite — before any
    /// save, as `noteOutsideChange` does for a local file. At most once per
    /// `remoteCheckInterval`, one at a time, bounded by
    /// `RemoteDocumentIO.checkTimeout`; an answer is dropped when the
    /// document has gone, saved, reloaded, moved or lost its connection
    /// since it asked.
    func checkRemoteOutsideChange(_ destination: RemoteShellDestination, now: Date = Date()) {
        guard isDirty, content == .text, !changedOnDisk, !saveConflict, !isSaving, !isDisconnected,
              remoteOutsideCheck == nil, let baseline = remoteBaseline
        else { return }
        if let last = remoteCheckedAt, now.timeIntervalSince(last) < Self.remoteCheckInterval { return }
        remoteCheckedAt = now
        let expectedPath = path
        let check = remoteStateCheck
        remoteOutsideCheck = Task { [weak self] in
            let state = await Task.detached(priority: .utility) {
                check(expectedPath, destination)
            }.value
            guard !Task.isCancelled, let self else { return }
            remoteOutsideCheck = nil
            guard path == expectedPath, remoteBaseline == baseline, isDirty, !isSaving, !isDisconnected,
                  !changedOnDisk, !saveConflict
            else { return }
            switch state {
            case .checksum(let sum) where sum != baseline && sum != remoteAcknowledged:
                remoteObserved = sum
                noteRemoteOutsideChange(deleted: false)
            case .missing where !remoteAcknowledgedDeletion:
                remoteObserved = nil
                noteRemoteOutsideChange(deleted: true)
            default:
                break
            }
        }
    }

    func cancelRemoteOutsideCheck() {
        remoteOutsideCheck?.cancel()
        remoteOutsideCheck = nil
    }

    /// Saves and waits for the text to be on disk — what the close prompt's
    /// Save needs, since a remote save lands later than `save()` returns.
    /// True when the text is on disk.
    public func saveAndWait() async -> Bool {
        if save() { return true }
        guard let saveTask else { return false }
        return await saveTask.value && !isDirty
    }

    /// Whether a terminal is connected to this document's host. The app
    /// calls it as terminals enter and leave ssh; a local, disconnected or
    /// snapshot document ignores it.
    ///
    /// Going away keeps the text — the user's edits included — on screen,
    /// read-only. Coming back re-reads a clean document, and one that never
    /// loaded, from the host.
    public func setConnected(_ connected: Bool) {
        guard case .remote(let destination) = location, isDisconnected == connected else { return }
        isDisconnected = !connected
        if connected {
            if content == .text, isDirty { return }
            loadFromRemote(destination)
        } else {
            invalidateReload()
            cancelRemoteOutsideCheck()
            clearSaveState()
            if content != .text {
                // Nothing to keep: say why there is nothing instead.
                apply(.unavailable(Self.connectionLostMessage(host: destination.host)), fingerprint: nil)
            }
        }
    }

    /// The editor's bar while a save over ssh is on its way.
    public nonisolated static var savingMessage: String {
        AppLocalization.string("Saving…", comment: "Bar above a file on a remote host while a save is on its way.")
    }

    /// What the bar says about a copy an interrupted in-place save left on
    /// the host (`remoteLeftoverBackup`): where it is — early in the
    /// sentence, so a narrow bar still shows it — and that the file may not
    /// be what it was. Terminal never removes it; only the user knows which
    /// bytes to keep.
    public nonisolated static func leftoverBackupMessage(_ path: String) -> String {
        AppLocalization.string(
            "Previous contents kept by an interrupted save: \(path) on the host. Compare them with this file, then remove that copy to save in place again.",
            comment: "Bar above a file on a remote host when a copy left by an interrupted save is still beside it. The placeholder is a path on that host."
        )
    }

    /// A save refused because the path on the host is no longer what it was
    /// read as (`RemoteDocumentIO.WriteOutcome.replaced`). A conflict: the
    /// bar offers Reload, which reads what is there now.
    public nonisolated static var remoteReplacedMessage: String {
        AppLocalization.string(
            "This file was replaced by a link, or its link now leads somewhere else, since you opened it. Reload it to see what is there now.",
            comment: "Save error for a file on a remote host whose path became a symbolic link, or whose link was pointed elsewhere, after it was opened."
        )
    }

    /// A save refused because another save of the same file holds its lock
    /// on the host — or one was killed before it could let go, which only
    /// the user can tell, so the lock's path is named and never removed.
    public nonisolated static func remoteBusyMessage(_ lock: String) -> String {
        AppLocalization.string(
            "Another save of this file is still running on the host. If none is, remove the folder \(lock) there, then save again.",
            comment: "Save error for a file on a remote host while another save of it holds its lock. The placeholder is the lock folder's path on that host."
        )
    }

    /// A save the client gave up on — no answer in time, the connection
    /// dropped — which may still be running on the host. The next save asks
    /// the host before it writes.
    public nonisolated static func remoteUnsettledMessage(_ reason: String) -> String {
        AppLocalization.string(
            "\(reason) The save may still be finishing on the host; Terminal checks before it saves this file again.",
            comment: "Save error for a file on a remote host when the save was cut off and may still be running there. The placeholder is the connection's own reason, a sentence."
        )
    }

    /// Shown for a remote file once no terminal is connected to its host.
    public nonisolated static func connectionLostMessage(host: String) -> String {
        AppLocalization.string(
            "Terminal is no longer connected to \(host). Connect to it in a terminal to work on this file.",
            comment: "Bar or placeholder for a file on a remote host after the terminal left ssh or the connection dropped. The placeholder is a hostname."
        )
    }
}

extension FileDocument.Location {
    /// Whether a document here can be saved at all: on this machine, or on
    /// a host reached over ssh. The file's own permissions are
    /// `FileDocument.isWritable`.
    public var canSave: Bool {
        switch self {
        case .local, .remote: true
        case .disconnected, .snapshot: false
        }
    }
}
