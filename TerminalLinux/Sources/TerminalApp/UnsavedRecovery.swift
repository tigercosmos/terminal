//
//  UnsavedRecovery.swift
//  TerminalLinux
//
//  New on Linux: macOS quits without asking about unsaved files at all, and
//  has no counterpart to a quit by signal.
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import ShellEditor
import WorkspaceModel

/// Copies of unsaved documents, written when a signal stops the app — a
/// session logging out, `kill`, Ctrl+C in the terminal that started it —
/// with nobody there to answer the unsaved-changes prompts.
///
/// Each such quit writes one set, `<state>/recovered/<time>-<pid>/`, that
/// mirrors where each document came from, so the path names the original:
///
///     recovered/2026-11-26-013000-4242/home/me/src/main.swift
///     recovered/2026-11-26-013000-4242/ssh/devbox/srv/app/config.toml
///
/// The copy is the editor's text as UTF-8, whatever encoding and line
/// breaks the file had. Every directory is 0700 and every copy 0600: they
/// hold what the user was typing. Nothing is ever written over: the set is
/// a new directory, each copy is created exclusively (`O_EXCL`), never
/// through a link (`O_NOFOLLOW`), and two documents of one name get a
/// second name (`main.swift.2`). A document shown in several panes is one
/// document, copied once. Bounded: at most `maximumDocuments` copies of at
/// most `maximumBytes` each, the editor's own limit — so in practice every
/// document — and a buffer past that is never copied out of the editor to
/// find out: at quit, after a paste of hundreds of megabytes, a copy of it
/// could take the memory every other copy needs. A set nothing could be
/// copied into is taken away again, so no launch tells of copies that do
/// not exist. Nothing here ever removes a copy; the user does, once told
/// (`pendingSets`).
///
/// Threading: main actor; the writes are small and the app is quitting.
package enum UnsavedRecovery {
    /// One unsaved document: where it is from and how to read what the
    /// editor holds.
    package struct Document {
        package var path: String
        /// The ssh host of a remote document; nil for a local one.
        package var host: String?
        /// The text's length in Unicode scalars, which the editor's buffer
        /// knows without a copy. A scalar is at least one UTF-8 byte, so a
        /// text longer than `maximumBytes` scalars is too large unread.
        package var characterCount: Int
        /// Copies the text out; called only for a document within bounds.
        package var text: @MainActor () -> String

        /// The memberwise initializer, which is otherwise internal: the
        /// check writes documents of its own.
        package init(path: String, host: String?, characterCount: Int, text: @escaping @MainActor () -> String) {
            self.path = path
            self.host = host
            self.characterCount = characterCount
            self.text = text
        }
    }

    static let maximumDocuments = 64
    package static let maximumBytes = FileDocument.maxTextBytes
    /// Left in a set once the user was told of it, so the next launch does
    /// not tell again.
    static let shownMarker = ".shown"

    package static func directory(in paths: AppPaths) -> URL {
        paths.stateDirectory.appendingPathComponent("recovered", isDirectory: true)
    }

    /// The documents behind unsaved pane contents — files, and the editable
    /// column of a diff or comparison — each once, however many panes show
    /// it. A terminal or a browser is never unsaved.
    package static func documents(of contents: [PaneContent]) -> [Document] {
        var seen: Set<ObjectIdentifier> = []
        return contents.compactMap { content in
            let document: FileDocument
            switch content {
            case .file(let file): document = file.document
            case .diff(let compare), .compare(let compare): document = compare.document
            case .session, .browser: return nil
            }
            guard seen.insert(ObjectIdentifier(document)).inserted else { return nil }
            // Without an editor buffer the text is the document's own
            // string, already in memory: counting it copies nothing.
            let count = (document.editorBuffer as? EditorBuffer)?.characterCount ?? document.text.unicodeScalars.count
            return Document(
                path: document.path, host: document.location.remoteHost, characterCount: count,
                text: { [document] in document.text }
            )
        }
    }

    /// What one quit wrote: the set, each copy made, and each document not
    /// copied with the reason.
    package struct Outcome: Equatable {
        package var set: URL?
        package var written: [URL] = []
        package var skipped: [(path: String, reason: String)] = []

        package static func == (left: Outcome, right: Outcome) -> Bool {
            left.set == right.set && left.written == right.written
                && left.skipped.map(\.path) == right.skipped.map(\.path)
        }
    }

    /// Writes `documents` as a new set under `directory`. Never throws: at
    /// quit there is nobody to tell, so what could not be copied is in the
    /// outcome, for the log.
    package static func write(_ documents: [Document], under directory: URL, now: Date = Date(), pid: Int32 = getpid()) -> Outcome {
        var outcome = Outcome()
        guard !documents.isEmpty else { return outcome }
        guard let set = makeSet(under: directory, now: now, pid: pid) else {
            outcome.skipped = documents.map { ($0.path, "the recovery directory could not be made") }
            return outcome
        }
        // Every directory this quit made, the set first, so a set that
        // ends up holding no copy can be taken down again.
        var made = [set]
        for (index, document) in documents.enumerated() {
            guard index < maximumDocuments else {
                outcome.skipped.append((document.path, "more than \(maximumDocuments) unsaved documents"))
                continue
            }
            // Checked before the text is copied out, and again on its UTF-8
            // length, which can be up to four bytes a character.
            guard document.characterCount <= maximumBytes else {
                outcome.skipped.append((document.path, "larger than \(maximumBytes) bytes"))
                continue
            }
            let text = document.text()
            guard text.utf8.count <= maximumBytes else {
                outcome.skipped.append((document.path, "larger than \(maximumBytes) bytes"))
                continue
            }
            let components = relativeComponents(of: document)
            guard let name = components.last else {
                outcome.skipped.append((document.path, "no file name"))
                continue
            }
            var parent = set
            for component in components.dropLast() {
                parent.appendPathComponent(component, isDirectory: true)
                guard let isNew = makePrivateDirectory(parent) else { break }
                if isNew { made.append(parent) }
            }
            guard isOwnDirectory(parent) else {
                outcome.skipped.append((document.path, "its directory could not be made"))
                continue
            }
            switch createCopy(text, named: name, in: parent) {
            case .success(let copy): outcome.written.append(copy)
            case .failure(let failure): outcome.skipped.append((document.path, failure.reason))
            }
        }
        if outcome.written.isEmpty {
            // Nothing was kept — a full disk, a quota, names too long — and
            // a set left behind would be announced as copies at the next
            // launch. Deepest first, and `rmdir`, which takes only an empty
            // directory: these are the directories made just above.
            for directory in made.reversed() { rmdir(directory.path) }
        } else {
            outcome.set = set
        }
        return outcome
    }

    /// The sets the user has not been told about yet, oldest first.
    package static func pendingSets(under directory: URL) -> [URL] {
        guard isOwnDirectory(directory),
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return [] }
        return names.sorted().compactMap { name -> URL? in
            let set = directory.appendingPathComponent(name, isDirectory: true)
            guard !name.hasPrefix("."), isOwnDirectory(set),
                  !FileManager.default.fileExists(atPath: set.appendingPathComponent(shownMarker).path),
                  holdsCopy(set)
            else { return nil }
            return set
        }
    }

    /// Whether `set` has a copy in it anywhere — one left empty by a quit
    /// that could keep nothing, and could not take it down either, is
    /// never announced.
    private static func holdsCopy(_ set: URL) -> Bool {
        guard let entries = FileManager.default.enumerator(
            at: set, includingPropertiesForKeys: [.isRegularFileKey], options: []
        ) else { return false }
        for case let entry as URL in entries where entry.lastPathComponent != shownMarker {
            if (try? entry.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true { return true }
        }
        return false
    }

    /// Marks `set` as told about.
    static func markShown(_ set: URL) {
        let descriptor = open(
            set.appendingPathComponent(shownMarker).path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600
        )
        if descriptor >= 0 { close(descriptor) }
    }

    // MARK: - Names

    /// Where a document's copy goes inside the set: its path's components,
    /// under `ssh/<host>` for a remote one. `.` and `..` are dropped —
    /// a remote path is whatever the host said — so nothing lands outside
    /// the set.
    static func relativeComponents(of document: Document) -> [String] {
        let pathComponents = document.path.split(separator: "/").map(String.init).filter { $0 != "." && $0 != ".." }
        guard let host = document.host else { return pathComponents }
        let safeHost = host.replacingOccurrences(of: "/", with: "%2F")
        return ["ssh", safeHost == "." || safeHost == ".." || safeHost.isEmpty ? "host" : safeHost] + pathComponents
    }

    private static func setName(now: Date, pid: Int32) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "\(formatter.string(from: now))-\(pid)"
    }

    /// A new, empty set directory: `<time>-<pid>`, with a number after it
    /// should one by that name exist.
    private static func makeSet(under directory: URL, now: Date, pid: Int32) -> URL? {
        guard (try? AppPaths.createDirectory(at: directory)) != nil, isOwnDirectory(directory) else { return nil }
        let base = setName(now: now, pid: pid)
        for attempt in 1...100 {
            let set = directory.appendingPathComponent(attempt == 1 ? base : "\(base)-\(attempt)", isDirectory: true)
            if mkdir(set.path, 0o700) == 0 { return set }
            guard errno == EEXIST else { return nil }
        }
        return nil
    }

    /// Makes `url` 0700 — true — or accepts it when it is a real directory
    /// of this user's already — false; inside a set, only an earlier copy's.
    /// Nil when neither.
    private static func makePrivateDirectory(_ url: URL) -> Bool? {
        if mkdir(url.path, 0o700) == 0 { return true }
        return errno == EEXIST && isOwnDirectory(url) ? false : nil
    }

    private static func isOwnDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid()
    }

    struct CopyFailure: Error {
        let reason: String
    }

    /// Creates `name` in `directory` — or `name.2`, `name.3`, … when taken —
    /// with mode 0600 from its first byte, and writes `text` to it as UTF-8,
    /// straight from the string's own storage. A copy that could not be
    /// written whole is removed: it is this code's own file, made a moment
    /// ago.
    private static func createCopy(_ text: String, named name: String, in directory: URL) -> Result<URL, CopyFailure> {
        for attempt in 1...100 {
            let url = directory.appendingPathComponent(attempt == 1 ? name : "\(name).\(attempt)")
            let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else {
                if errno == EEXIST { continue }
                return .failure(CopyFailure(reason: String(cString: strerror(errno))))
            }
            // The umask can only clear bits; set the mode on the descriptor
            // too, so it is 0600 whatever the mask.
            fchmod(descriptor, 0o600)
            var text = text
            let failure: Int32? = text.withUTF8 { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = Glibc.write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                    if count < 0 {
                        if errno == EINTR { continue }
                        return errno
                    }
                    offset += count
                }
                return fsync(descriptor) == 0 ? nil : errno
            }
            let closed = close(descriptor) == 0 ? nil : errno
            if let failure = failure ?? closed {
                unlink(url.path)
                return .failure(CopyFailure(reason: String(cString: strerror(failure))))
            }
            return .success(url)
        }
        return .failure(CopyFailure(reason: "too many copies of the same name"))
    }
}
