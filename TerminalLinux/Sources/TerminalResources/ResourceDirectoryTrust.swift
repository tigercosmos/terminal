//
//  ResourceDirectoryTrust.swift
//  TerminalLinux
//

import Foundation

/// Whether a directory `AppResources` would read from is this user's to
/// trust: the agent integrations and the automation skill found there are
/// copied into the user's agent configuration, and its catalogs and fonts are
/// parsed by the app. A directory someone else can write to — or rename an
/// entry of — could hand the app their files instead.
///
/// Checked by path with `lstat`, and safe against a later swap because of
/// what it demands: every directory read from, and each one between it and
/// the binary, is a real directory (not a symlink) owned by this user or
/// root and writable by no one else — so no one else can change it after
/// the check. The directories above those, up to `/`, are where the user
/// chose to put the checkout or the prefix, and must only not let just
/// anyone rename what is in them: writable by others or a shared group only
/// with the sticky bit (`/tmp`), which lets an entry be renamed only by its
/// owner. Their owner is not checked, as ssh's StrictModes would: a CI
/// runner's work directory belongs to the runner's account, not to the
/// user the tests run as, and whoever owns a directory above the checkout
/// could as well have replaced the binary itself.
///
/// Group write is allowed only for the user's private group — the group of
/// their own name with no other member, as Ubuntu and Fedora make for each
/// user and a umask of 002 then leaves every new directory group-writable to.
///
/// What is handed out from those directories — a catalog, the fonts, the
/// icon set, the agent integrations, the skill — is held to the same rule
/// as it is resolved (`trustsResource`): a file is a regular one, not a
/// symlink, owned by this user or root and writable by no one else, and a
/// directory is a trusted holder whose every entry is trusted in turn. A
/// trusted holder can still hold a symlink to someone else's directory, or
/// a hard link to someone else's file, and their changes would reach the
/// user's agent configuration through it.
nonisolated struct ResourceDirectoryTrust: Equatable, Sendable {
    /// What `lstat` says of a directory or file, as far as the rule needs.
    struct Status: Equatable, Sendable {
        var isDirectory: Bool
        var isRegularFile = false
        var owner: uid_t
        var group: gid_t
        var mode: mode_t
    }

    /// Whose directories are trusted: this user, and root.
    let user: uid_t
    /// The user's private group, if they have one; nil otherwise.
    let privateGroup: gid_t?

    init(user: uid_t, privateGroup: gid_t?) {
        self.user = user
        self.privateGroup = privateGroup
    }

    /// The running process's: its effective user, and that user's private
    /// group when the group database says it is one.
    static let current = ResourceDirectoryTrust(user: geteuid(), privateGroup: privateGroup(of: geteuid()))

    /// Whether `status` is of a directory read from, or between one and the
    /// binary: no one but its owner can change what is in it.
    func isTrustedHolder(_ status: Status) -> Bool {
        isOwned(status) && !isWritableByOthers(status)
    }

    /// Whether `status` is of a directory above those, up to `/`: no one
    /// but its owner, or an entry's, can rename what is in it.
    func isTrustedAncestor(_ status: Status) -> Bool {
        status.isDirectory && (!isWritableByOthers(status) || status.mode & S_ISVTX != 0)
    }

    /// Whether `status` is of a file handed out: a regular file no one but
    /// its owner can change.
    func isTrustedFile(_ status: Status) -> Bool {
        status.isRegularFile && (status.owner == user || status.owner == 0) && !isWritableByOthers(status)
    }

    private func isOwned(_ status: Status) -> Bool {
        status.isDirectory && (status.owner == user || status.owner == 0)
    }

    private func isWritableByOthers(_ status: Status) -> Bool {
        if status.mode & S_IWOTH != 0 { return true }
        return status.mode & S_IWGRP != 0 && status.group != privateGroup
    }

    /// Whether `holders` (directories read from, and those between them and
    /// the binary) and every directory above the first of them are trusted.
    /// `holders` are absolute, standardized paths; the first is the topmost.
    func trusts(holders: [String], statusOf: (String) -> Status? = Self.lstatus) -> Bool {
        guard let top = holders.first else { return false }
        for path in holders {
            guard let status = statusOf(path), isTrustedHolder(status) else { return false }
        }
        var ancestor = URL(fileURLWithPath: top).deletingLastPathComponent().path
        while true {
            guard let status = statusOf(ancestor), isTrustedAncestor(status) else { return false }
            let parent = URL(fileURLWithPath: ancestor).deletingLastPathComponent().path
            if parent == ancestor { return true }
            ancestor = parent
        }
    }

    /// Whether the resource at `path`, below trusted holders, may be handed
    /// out: a trusted file, or a trusted holder and everything below it,
    /// each trusted the same way. Anything else in it — a symlink, a FIFO —
    /// spoils it.
    func trustsResource(
        at path: String, statusOf: (String) -> Status? = Self.lstatus,
        entriesOf: (String) -> [String]? = Self.entries
    ) -> Bool {
        guard let status = statusOf(path) else { return false }
        guard status.isDirectory else { return isTrustedFile(status) }
        guard isTrustedHolder(status), let names = entriesOf(path) else { return false }
        return names.allSatisfy { trustsResource(at: path + "/" + $0, statusOf: statusOf, entriesOf: entriesOf) }
    }

    /// `lstat` of `path`: a symlink is neither a directory nor a regular
    /// file.
    static func lstatus(_ path: String) -> Status? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Status(
            isDirectory: info.st_mode & S_IFMT == S_IFDIR, isRegularFile: info.st_mode & S_IFMT == S_IFREG,
            owner: info.st_uid, group: info.st_gid, mode: info.st_mode & 0o7777
        )
    }

    /// The names in the directory at `path`, `.` and `..` aside; nil when
    /// it cannot be read.
    static func entries(_ path: String) -> [String]? {
        try? FileManager.default.contentsOfDirectory(atPath: path)
    }

    /// The private group of `user`: their primary group, when it has their
    /// name and no member but them.
    static func privateGroup(of user: uid_t) -> gid_t? {
        guard let account = getpwuid(user), let name = account.pointee.pw_name else { return nil }
        let userName = String(cString: name)
        let groupID = account.pointee.pw_gid
        guard let group = getgrgid(groupID), let groupName = group.pointee.gr_name,
              String(cString: groupName) == userName
        else { return nil }
        var member = group.pointee.gr_mem
        while let entry = member?.pointee {
            guard String(cString: entry) == userName else { return nil }
            member = member?.advanced(by: 1)
        }
        return groupID
    }
}
