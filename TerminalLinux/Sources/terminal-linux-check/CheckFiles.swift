//
//  CheckFiles.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation

/// Removes the one file or symlink at `path` that a check step made itself:
/// `unlink`, which refuses a directory, and never `FileManager.removeItem`,
/// which would take a directory found at the path with everything in it.
/// Throws when nothing was removed.
func removeCheckFile(_ path: String) throws {
    guard unlink(path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
