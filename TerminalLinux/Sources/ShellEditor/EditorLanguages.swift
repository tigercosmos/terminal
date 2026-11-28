//
//  EditorLanguages.swift
//  TerminalLinux
//
//  The file-name tables of terminal/SyntaxHighlighting.swift
//  (`SyntaxHighlighting.language(for:)`) at c8401e4.
//

import CGtk
import Foundation

/// Which GtkSourceView language highlights a file.
///
/// macOS highlights with tree-sitter grammars it bundles, matched by
/// extension and then by a few well-known names. Every one of those
/// languages has a GtkSourceView 5.4 definition, so the same table maps to
/// them here first, and a file the table misses goes to GtkSourceView's own
/// guess from its globs and the content type its first bytes suggest — a
/// shebang, say — which covers far more languages than macOS has. What is
/// lost against tree-sitter is accuracy and injections: code fences in
/// Markdown, `<script>` in HTML and Rust macro bodies are not highlighted
/// as their own language.
enum EditorLanguages {
    /// GtkSourceView language IDs for macOS's extensions.
    static let byExtension: [String: String] = [
        "swift": "swift",
        "js": "js", "mjs": "js", "cjs": "js", "jsx": "jsx",
        "ts": "typescript", "mts": "typescript", "cts": "typescript", "tsx": "typescript-jsx",
        "json": "json", "jsonc": "json", "json5": "json",
        "py": "python3", "pyi": "python3", "pyw": "python3",
        "rb": "ruby", "rake": "ruby", "gemspec": "ruby",
        "rs": "rust",
        "go": "go",
        "c": "c", "h": "chdr",
        "cc": "cpp", "cpp": "cpp", "cxx": "cpp", "c++": "cpp",
        "hpp": "cpphdr", "hh": "cpphdr", "hxx": "cpphdr", "h++": "cpphdr",
        "cs": "c-sharp",
        "css": "css",
        "html": "html", "htm": "html", "xhtml": "html",
        "java": "java",
        "php": "php", "phtml": "php",
        "sh": "sh", "bash": "sh", "zsh": "sh", "ksh": "sh",
        "sql": "sql",
        "toml": "toml",
        "yaml": "yaml", "yml": "yaml",
        "md": "markdown", "markdown": "markdown", "mdown": "markdown", "mkd": "markdown", "mdx": "markdown",
    ]

    static let byName: [String: String] = [
        ".bashrc": "sh", ".bash_profile": "sh", ".profile": "sh",
        ".zshrc": "sh", ".zprofile": "sh", ".zshenv": "sh",
        "gemfile": "ruby", "rakefile": "ruby", "podfile": "ruby", "brewfile": "ruby",
    ]

    /// The language for a file at `path` whose text begins with `head`, or
    /// nil for plain text. The returned language belongs to GtkSourceView's
    /// default manager and lives as long as the process.
    static func language(for path: String, head: String) -> OpaquePointer? {
        guard let manager = gtk_source_language_manager_get_default() else { return nil }
        if let id = languageID(forName: path), let language = gtk_source_language_manager_get_language(manager, id) {
            return language
        }
        let name = (path as NSString).lastPathComponent
        // Only the first bytes: `g_content_type_guess` sniffs magic numbers
        // and shebangs, which sit at the start.
        let sample = Array(head.utf8.prefix(4096))
        var uncertain: gboolean = 0
        let contentType = sample.withUnsafeBufferPointer { buffer in
            g_content_type_guess(name, buffer.baseAddress, gsize(buffer.count), &uncertain)
        }
        defer { g_free(contentType) }
        return gtk_source_language_manager_guess_language(manager, name, contentType)
    }

    /// The macOS table's answer, by extension and then by name.
    static func languageID(forName path: String) -> String? {
        let name = (path as NSString).lastPathComponent.lowercased()
        let pathExtension = (name as NSString).pathExtension
        if !pathExtension.isEmpty, let id = byExtension[pathExtension] { return id }
        return byName[name]
    }

    /// The language's ID, for tests and the self-check.
    static func id(of language: OpaquePointer?) -> String? {
        guard let language, let id = gtk_source_language_get_id(language) else { return nil }
        return String(cString: id)
    }
}
