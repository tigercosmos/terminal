//
//  UntrustedText.swift
//  TerminalCore
//

import Foundation

/// Text someone else chose, made safe to show and cheap to hold: file names,
/// paths, branch names, commit subjects and authors, Git's own output, a web
/// page's title and address, what an agent's hook reports, a terminal's
/// screen.
///
/// Anyone who can write a file or a commit — a cloned repository, an
/// archive, an agent, a host over ssh, a web page — picks these strings. A
/// label does not interpret them as markup, but it does honour what is in
/// them: a newline adds a line to a one-line row or to a confirmation, and a
/// bidirectional override reorders the rest of the name, so
/// `invoice\u{202E}fdp.exe` reads as `invoiceexe.pdf` and a revert question
/// can appear to name another file. And a label lays its text out whole, so
/// a multi-megabyte title — one character can be a base letter under a
/// million combining marks — stalls whatever shows it.
///
/// Every view of such text goes through this one rule, so a name reads the
/// same in a row, in a toolbar, in a tab and in the question that acts on
/// it. Display only: every operation — open, rename, trash, revert, switch,
/// save — uses the real string.
///
/// What a form changes:
/// - ``singleLine(_:)``: C0 controls and DEL become their Control Pictures
///   (U+2400…, ␡) — a newline in a name is a visible ␊, a tab ␉; C1
///   controls, the Unicode line and paragraph separators, and every
///   default-ignorable code point become U+FFFD. Drawn as themselves they
///   are invisible, and reorder the text, break it into lines, or hide
///   between two letters — `re\u{200B}port.txt` would read as `report.txt`,
///   another file, in the question that trashes it.
/// - ``multiLine(_:)``: the same, keeping newlines and tabs.
/// - ``singleLineProse(_:)``: text a person wrote — a commit's subject, an
///   author's name, a page's title — shown as ``singleLine(_:)`` shows a
///   name, except for the few invisible characters that are part of how
///   its emoji and its scripts draw, each kept only where it does that: a
///   variation selector right after a character that takes one, a joiner
///   between two emoji or two letters of a script that joins, tag
///   characters inside a flag. Anywhere else — at the start, doubled,
///   after a space, between Latin letters — it is U+FFFD as in a name, and
///   so is every other default-ignorable code point, the bidirectional
///   formatting characters first. A name never uses this form: it is what
///   an operation acts on, and `re\u{200D}port.txt` is another file.
/// - ``plainLine(_:)``: running text rather than a name, where a picture
///   would be noise — every control and separator a space, so words stay
///   apart, and the bidirectional formatting characters removed. The other
///   default-ignorable code points are kept: prose is not acted on by name,
///   and its emoji need their joiners and variation selectors.
///
/// The default-ignorable code points are Unicode's
/// `Default_Ignorable_Code_Point` property (DerivedCoreProperties.txt,
/// Unicode 15.1), exactly: U+00AD soft hyphen; U+034F combining grapheme
/// joiner; U+061C Arabic letter mark; U+115F–1160 and U+3164, U+FFA0 the
/// Hangul fillers; U+17B4–17B5 Khmer inherent vowels; U+180B–180F the
/// Mongolian variation selectors and vowel separator; U+200B–200F the zero
/// width space, non-joiner and joiner and the directional marks;
/// U+202A–202E the embeddings and overrides; U+2060–206F the word joiner,
/// invisible operators, isolates and deprecated format characters; U+FE00–
/// FE0F variation selectors; U+FEFF the zero width no-break space;
/// U+FFF0–FFF8 unassigned; U+1BCA0–1BCA3 shorthand format controls;
/// U+1D173–1D17A musical format controls; U+E0000–E0FFF the tag characters
/// and supplementary variation selectors.
///
/// Markup escaping is not part of any form: it belongs to the one sink that
/// reads markup (Pango's, on Linux), applied there, explicitly, after this.
///
/// The bounds cut on a whole Unicode scalar, never on a `Character`: one
/// character has no length limit, and a bound counted in characters would
/// keep that whole million.
public nonisolated enum UntrustedText {
    // MARK: - Showing

    /// `text` for a one-line label, a tooltip line, an accessible name or a
    /// confirmation's line.
    public static func singleLine(_ text: String) -> String {
        mapped(text) { visible($0, keepingLayout: false).map { [$0] } }
    }

    /// `text` for a block of several lines — Git's own output — with its
    /// newlines and tabs kept and every other character treated as in
    /// ``singleLine(_:)``.
    public static func multiLine(_ text: String) -> String {
        mapped(text) { visible($0, keepingLayout: true).map { [$0] } }
    }

    /// `text` a person wrote, for a one-line label: ``singleLine(_:)``, but
    /// with the variation selectors, joiners and tag characters of its emoji
    /// and its scripts drawn as themselves where they belong to the
    /// character before them (``keepsInProse(_:at:)``,
    /// ``flagTagEnd(_:at:)``); the string itself, uncopied, when there is
    /// nothing to show. No several-line form: nothing shows a commit's
    /// body yet.
    public static func singleLineProse(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { visible($0, keepingLayout: false) != nil }) else { return text }
        let scalars = Array(text.unicodeScalars)
        var shown = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            if let end = flagTagEnd(scalars, at: index) {
                shown.append(contentsOf: scalars[index..<end])
                index = end
                continue
            }
            let scalar = scalars[index]
            if isDefaultIgnorable(scalar), keepsInProse(scalars, at: index) {
                shown.append(scalar)
            } else {
                shown.append(visible(scalar, keepingLayout: false) ?? scalar)
            }
            index += 1
        }
        return String(shown)
    }

    /// `text` as one line of running prose: each control character (C0, DEL,
    /// C1) and line or paragraph separator a space, each bidirectional
    /// formatting character removed. Never longer, in bytes or scalars, than
    /// `text`, so a bound taken first still holds.
    public static func plainLine(_ text: String) -> String {
        mapped(text) { scalar in
            if isBidirectionalFormatting(scalar) { return [] }
            return isControl(scalar) || isLineOrParagraphSeparator(scalar) ? [" "] : nil
        }
    }

    /// Whether `scalar` is one of the characters ``singleLine(_:)`` would not
    /// draw as itself.
    public static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        visible(scalar, keepingLayout: false) != nil
    }

    /// What ``singleLine(_:)`` or ``multiLine(_:)`` shows `scalar` as, or nil
    /// to show it as itself.
    private static func visible(_ scalar: Unicode.Scalar, keepingLayout: Bool) -> Unicode.Scalar? {
        switch scalar.value {
        case 0x0A where keepingLayout, 0x09 where keepingLayout:
            return nil
        case 0x00...0x1F:
            return Unicode.Scalar(0x2400 + scalar.value)
        case 0x7F:
            return "\u{2421}"
        case 0x80...0x9F:
            return "\u{FFFD}"
        default:
            return isDefaultIgnorable(scalar) || isLineOrParagraphSeparator(scalar) ? "\u{FFFD}" : nil
        }
    }

    /// Unicode's `Default_Ignorable_Code_Point`, which the bidirectional
    /// formatting characters are part of; see the type's comment.
    private static func isDefaultIgnorable(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00AD, 0x034F, 0x061C, 0x115F...0x1160, 0x17B4...0x17B5, 0x180B...0x180F,
             0x200B...0x200F, 0x202A...0x202E, 0x2060...0x206F, 0x3164, 0xFE00...0xFE0F,
             0xFEFF, 0xFFA0, 0xFFF0...0xFFF8, 0x1BCA0...0x1BCA3, 0x1D173...0x1D17A,
             0xE0000...0xE0FFF:
            true
        default:
            false
        }
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value)
    }

    private static func isLineOrParagraphSeparator(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value == 0x2028 || scalar.value == 0x2029
    }

    /// The Arabic letter mark, the left-to-right and right-to-left marks,
    /// and the embeddings, overrides and isolates with their pops: what the
    /// Unicode bidirectional algorithm obeys without drawing anything.
    private static func isBidirectionalFormatting(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: true
        default: false
        }
    }

    // MARK: - Prose

    /// Whether prose draws the default-ignorable `scalars[index]` as
    /// itself: only where it is part of how the character before it draws.
    /// The rule is kept small enough to be plainly right:
    /// - U+FE0E and U+FE0F, text and emoji presentation, right after an
    ///   emoji character — the digits, # and * of a keycap among them, so
    ///   `1\u{FE0F}\u{20E3}` is 1️⃣ — and any variation selector (U+FE00–
    ///   FE0F, U+E0100–E01EF) right after a CJK ideograph, whose variants a
    ///   Japanese name can need.
    /// - U+200D zero width joiner between two emoji characters outside
    ///   ASCII, the first possibly followed by its kept U+FE0F: the emoji
    ///   ZWJ sequences, 👨‍👩‍👧, 🧑🏽‍💻, 🏳️‍🌈.
    /// - U+180B–180D and U+180F, the Mongolian free variation selectors,
    ///   right after a Mongolian letter, whose written form they choose.
    /// - U+200C and U+200D between two letters or combining marks of one of
    ///   the scripts that write joiners between letters (``JoiningScript``):
    ///   क्‍ष, می‌خواهم. Between letters of any other script — `é\u{200D}é`
    ///   — a joiner joins nothing and is shown.
    ///
    /// So a selector or a joiner at the start, after a space, doubled, or
    /// at the end is shown, and so is every other default-ignorable code
    /// point. Tag characters are kept by ``flagTagEnd(_:at:)``.
    private static func keepsInProse(_ scalars: [Unicode.Scalar], at index: Int) -> Bool {
        guard index > 0 else { return false }
        let previous = scalars[index - 1]
        let value = scalars[index].value
        switch value {
        case 0xFE00...0xFE0F, 0xE0100...0xE01EF:
            if previous.properties.isIdeographic { return true }
            return (value == 0xFE0E || value == 0xFE0F) && previous.properties.isEmoji
        case 0x180B...0x180D, 0x180F:
            return joiningScript(of: previous, letterOnly: true) == .mongolian
        case 0x200C, 0x200D:
            guard index + 1 < scalars.count else { return false }
            let next = scalars[index + 1]
            if let script = joiningScript(of: previous), joiningScript(of: next) == script { return true }
            guard value == 0x200D, isJoinedEmoji(next) else { return false }
            return isJoinedEmoji(previous) || (previous.value == 0xFE0F && keepsInProse(scalars, at: index - 1))
        default:
            return false
        }
    }

    /// The scripts that write a zero width joiner or non-joiner between
    /// letters to choose how they join — a conjunct, a half form, a
    /// letter's connected or separate form. Only between two letters of the
    /// same one of these does prose keep a joiner. Any script not here
    /// shows its joiners: a false alarm in a rare script costs a U+FFFD,
    /// never a hidden character.
    private enum JoiningScript {
        /// Arabic and the scripts of the blocks around it — Syriac, Thaana,
        /// N'Ko, Samaritan, Mandaic — and Arabic's presentation forms: the
        /// non-joiner between letters is ordinary Persian, می‌خواهم.
        case arabic
        /// The Brahmic scripts of India and Sri Lanka, Devanagari to
        /// Sinhala, with Devanagari's and the Vedic extensions: a joiner
        /// after a virama asks for a half form, क्‍ष.
        case indic
        case tibetan
        case myanmar
        case khmer
        /// Which also takes its own free variation selectors.
        case mongolian
    }

    /// The joining script `scalar` is a letter or combining mark of — a mark
    /// too, since a virama ends the letter before a joiner — or nil. With
    /// `letterOnly`, a letter alone: what a Mongolian selector follows.
    private static func joiningScript(of scalar: Unicode.Scalar, letterOnly: Bool = false) -> JoiningScript? {
        // Never an invisible one itself: the Mongolian selectors and the
        // Khmer inherent vowels are marks inside these ranges.
        guard !isDefaultIgnorable(scalar) else { return nil }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
            break
        case .nonspacingMark, .spacingMark, .enclosingMark:
            guard !letterOnly else { return nil }
        default:
            return nil
        }
        switch scalar.value {
        case 0x0600...0x08FF, // Arabic, Syriac, Arabic Supplement, Thaana, N'Ko, Samaritan, Mandaic,
                              // Syriac Supplement, Arabic Extended-B and -A
             0xFB50...0xFDFF, // Arabic Presentation Forms-A
             0xFE70...0xFEFE, // Arabic Presentation Forms-B
             0x10EC0...0x10EFF: // Arabic Extended-C
            return .arabic
        case 0x0900...0x0DFF, // Devanagari, Bengali, Gurmukhi, Gujarati, Oriya, Tamil, Telugu,
                              // Kannada, Malayalam, Sinhala
             0x1CD0...0x1CFF, // Vedic Extensions
             0xA8E0...0xA8FF: // Devanagari Extended
            return .indic
        case 0x0F00...0x0FFF: // Tibetan
            return .tibetan
        case 0x1000...0x109F, // Myanmar
             0xA9E0...0xA9FF, // Myanmar Extended-B
             0xAA60...0xAA7F: // Myanmar Extended-A
            return .myanmar
        case 0x1780...0x17FF: // Khmer
            return .khmer
        case 0x1800...0x18AF, // Mongolian
             0x11660...0x1167F: // Mongolian Supplement
            return .mongolian
        default:
            return nil
        }
    }

    /// An emoji character outside ASCII — the skin-tone modifiers among
    /// them: what an emoji ZWJ sequence joins.
    private static func isJoinedEmoji(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value > 0x7F && scalar.properties.isEmoji
    }

    /// The end of the flag tag sequence starting at `scalars[index]`, if one
    /// does: U+1F3F4 waving black flag, one to ``maxFlagTags`` tag digits
    /// and small tag letters, and U+E007F cancel tag — 🏴󠁧󠁢󠁳󠁣󠁴󠁿 is U+1F3F4 and
    /// the tags for `gbsct`. Bounded, so a flag cannot carry a hidden
    /// sentence spelled in tags.
    private static func flagTagEnd(_ scalars: [Unicode.Scalar], at index: Int) -> Int? {
        guard scalars[index].value == 0x1F3F4 else { return nil }
        var end = index + 1
        while end < scalars.count, end - index <= maxFlagTags, isFlagTag(scalars[end]) { end += 1 }
        guard end - index > 1, end < scalars.count, scalars[end].value == 0xE007F else { return nil }
        return end + 1
    }

    /// The longest code a flag's tags spell: a region and a subdivision,
    /// CLDR's subdivision identifiers, are at most seven letters and digits.
    private static let maxFlagTags = 7

    /// The tag digits and small tag letters a flag's code is spelled in.
    private static func isFlagTag(_ scalar: Unicode.Scalar) -> Bool {
        (0xE0030...0xE0039).contains(scalar.value) || (0xE0061...0xE007A).contains(scalar.value)
    }

    /// `text` with each scalar `replacement` answers for replaced by what it
    /// returns; the string itself, uncopied, when none is.
    private static func mapped(_ text: String, _ replacement: (Unicode.Scalar) -> [Unicode.Scalar]?) -> String {
        guard text.unicodeScalars.contains(where: { replacement($0) != nil }) else { return text }
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if let replaced = replacement(scalar) {
                scalars.append(contentsOf: replaced)
            } else {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    // MARK: - Bounding

    /// `text`'s longest prefix of at most `maxBytes` UTF-8 bytes that ends on
    /// a whole scalar. Bytes, for what is stored or sent: a response, a
    /// snapshot, a page's address.
    public static func prefix(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var scalars = String.UnicodeScalarView()
        var used = 0
        for scalar in text.unicodeScalars {
            let size = UTF8.width(scalar)
            guard used + size <= maxBytes else { break }
            used += size
            scalars.append(scalar)
        }
        return String(scalars)
    }

    /// `text`'s first `maxScalars` Unicode scalars, found without walking
    /// past them. For what a view lays out, where the cost is per scalar.
    public static func prefix(_ text: String, maxScalars: Int) -> String {
        let scalars = text.unicodeScalars
        guard let end = scalars.index(scalars.startIndex, offsetBy: max(maxScalars, 0), limitedBy: scalars.endIndex)
        else { return text }
        return String(scalars[..<end])
    }

    /// `text`'s last `maxScalars` Unicode scalars: the tail of a screen,
    /// where only the end is shown.
    public static func suffix(_ text: String, maxScalars: Int) -> String {
        let scalars = text.unicodeScalars
        guard let start = scalars.index(scalars.endIndex, offsetBy: -max(maxScalars, 0), limitedBy: scalars.startIndex)
        else { return text }
        return String(scalars[start...])
    }

    /// Whether `text` has more than `limit` Unicode scalars, found without
    /// walking past the limit.
    public static func isLonger(_ text: String, thanScalars limit: Int) -> Bool {
        let scalars = text.unicodeScalars
        return scalars.index(scalars.startIndex, offsetBy: max(limit, 0), limitedBy: scalars.endIndex)
            .map { $0 != scalars.endIndex } ?? false
    }

    /// `text`, or its first `limit - 1` Unicode scalars and an ellipsis when
    /// it has more than `limit`: never more than `limit` scalars. A cut
    /// between scalars can split a character, which only drops marks.
    public static func abbreviated(_ text: String, maxScalars limit: Int) -> String {
        guard isLonger(text, thanScalars: limit) else { return text }
        return prefix(text, maxScalars: limit - 1) + "…"
    }

    /// At most `maxBytes` bytes of the C string `cString`, read no further
    /// than that — a page's multi-megabyte title is never copied whole — and
    /// cut back to a whole scalar. Nil for no string. Bytes that are not
    /// UTF-8 decode as U+FFFD.
    public static func string(_ cString: UnsafePointer<CChar>?, maxBytes: Int) -> String? {
        boundedString(cString, maxBytes: maxBytes)?.text
    }

    /// What ``string(_:maxBytes:)`` reads, and whether the C string went on
    /// past `maxBytes`. When `isTruncated`, `text` is only the string's start
    /// — fine to show, cut, but never a value to act on in the string's
    /// place: a link opened, loaded or handed to another application from it
    /// would be a different link. Nil for no string.
    public static func boundedString(
        _ cString: UnsafePointer<CChar>?, maxBytes: Int
    ) -> (text: String, isTruncated: Bool)? {
        guard let cString else { return nil }
        let limit = max(maxBytes, 0)
        var length = 0
        while length <= limit, cString[length] != 0 { length += 1 }
        let isTruncated = length > limit
        if isTruncated {
            length = limit
            // Back off a cut sequence: `cString[limit]` was read above and is
            // not the terminator, so every index looked at here is in the
            // string.
            while length > 0, UInt8(bitPattern: cString[length]) & 0xC0 == 0x80 { length -= 1 }
        }
        let text = cString.withMemoryRebound(to: UInt8.self, capacity: max(length, 1)) {
            String(decoding: UnsafeBufferPointer(start: $0, count: length), as: UTF8.self)
        }
        return (text, isTruncated)
    }
}
