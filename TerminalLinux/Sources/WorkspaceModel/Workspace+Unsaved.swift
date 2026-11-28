//
//  Workspace+Unsaved.swift
//  TerminalLinux
//
//  New on Linux: macOS closes a project, and quits, without asking about
//  unsaved files.
//

import Foundation
import TerminalCore

extension Project {
    /// Every file and comparison in this project with edits not on disk.
    public var unsavedContents: [PaneContent] {
        tabs.flatMap(\.allContents).filter(\.isDirty)
    }

    public var hasUnsavedContent: Bool {
        tabs.contains { $0.allContents.contains(where: \.isDirty) }
    }

    /// Of `targets`, about to close, the ones to ask about: unsaved, one
    /// per document — an editor tab and a diff of the same file share one —
    /// and none whose document stays open in a view outside `targets`,
    /// which still shows the edits, so closing this one loses nothing.
    func unsavedToConfirm(closing targets: [PaneContent]) -> [PaneContent] {
        let closing = Set(targets.map(\.id))
        let everything = (workspace?.projects ?? [self]).flatMap { $0.tabs.flatMap(\.allContents) }
        return Self.unsaved(targets, keptOpenBy: everything.filter { !closing.contains($0.id) })
    }

    /// `targets`' unsaved contents, one per document, leaving out documents
    /// that one of `remaining` still shows.
    static func unsaved(_ targets: [PaneContent], keptOpenBy remaining: [PaneContent]) -> [PaneContent] {
        let kept = Set(remaining.compactMap(\.editedDocument).map(ObjectIdentifier.init))
        var asked: Set<ObjectIdentifier> = []
        return targets.filter { content in
            guard content.isDirty else { return false }
            guard let document = content.editedDocument else { return true }
            let identity = ObjectIdentifier(document)
            guard !kept.contains(identity) else { return false }
            return asked.insert(identity).inserted
        }
    }
}

extension PaneContent {
    /// The document whose edits this content shows: a file's, or a
    /// comparison's right column. Nil for a terminal or a browser.
    var editedDocument: FileDocument? {
        switch self {
        case .file(let file): file.document
        case .diff(let compare), .compare(let compare): compare.document
        case .session, .browser: nil
        }
    }
}

extension Workspace {
    /// Asks about every unsaved document in `projects` — every project when
    /// nil — one prompt at a time through `confirmUnsavedClose`, before
    /// anything is closed: what quitting, closing the window and closing a
    /// project do before any terminal ends. True when every prompt let its
    /// document go (saved, or Don't Save) or there was nothing unsaved;
    /// false at the first Cancel, which leaves everything open — documents
    /// answered earlier included, as a batch close does.
    ///
    /// Each document is brought on screen before its prompt, so the prompt
    /// names the pane behind it. With nothing installed to ask, false
    /// whenever anything is unsaved: nothing unsaved is lost unasked.
    public func confirmClosingUnsaved(in projects: [Project]? = nil) async -> Bool {
        let scope = projects ?? self.projects
        // One prompt per document, and none for a document a project that
        // stays open still shows.
        let closing = scope.flatMap { $0.tabs.flatMap(\.allContents) }
        let remaining = self.projects.filter { project in !scope.contains { $0 === project } }
            .flatMap { $0.tabs.flatMap(\.allContents) }
        let unsaved = Project.unsaved(closing, keptOpenBy: remaining)
        guard !unsaved.isEmpty else { return true }
        guard let confirm = confirmUnsavedClose else { return false }
        for content in unsaved where content.isDirty {
            // Saved meanwhile — by the prompt before, for a file open twice.
            revealSession(id: content.id)
            guard await confirm(content) else { return false }
        }
        return true
    }
}
