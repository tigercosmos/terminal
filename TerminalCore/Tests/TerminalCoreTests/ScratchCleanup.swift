//
//  ScratchCleanup.swift
//  TerminalCore
//

import Foundation

/// How a test takes away the scratch files it made in the temporary
/// directory, once it is done with them.
///
/// On macOS exactly as these tests always did it: the item goes, with
/// everything below it. On Linux nothing a test runs removes a directory
/// tree — a walk that removes follows whatever is below the scratch root, a
/// bind or FUSE mount that appeared there included, and empties it — so a
/// directory is left behind where the test made it, and only a single file
/// is unlinked (`unlink` fails on a directory, and never follows a link).
/// The Linux tests' `TreeRemovalScanTests` reads these sources for any other
/// removal.
nonisolated enum ScratchCleanup {
    static func remove(_ url: URL) {
        #if os(Linux)
        unlink(url.path)
        #else
        try? FileManager.default.removeItem(at: url)
        #endif
    }

    static func remove(atPath path: String) {
        remove(URL(fileURLWithPath: path))
    }
}
