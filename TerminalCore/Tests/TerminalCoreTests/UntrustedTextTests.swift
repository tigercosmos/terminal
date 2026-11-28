//
//  UntrustedTextTests.swift
//  TerminalCore
//

import Foundation
import Testing

@testable import TerminalCore

/// The one rule for showing and bounding text someone else chose. Every
/// frontend view of a name, a title or a hook's report goes through it, so
/// these are the cases each of them relies on.
struct UntrustedTextTests {
    /// One character, for a bound to be measured against: a letter and a
    /// hundred thousand combining acute accents.
    static let enormousCharacter = "e" + String(repeating: "\u{0301}", count: 100_000)

    /// Every character that must never be drawn as itself, by the scalar a
    /// one-line form draws instead.
    static let hidden: [(String, String)] = [
        ("\u{0}", "\u{2400}"), ("\u{7}", "\u{2407}"), ("\u{9}", "\u{2409}"), ("\u{A}", "\u{240A}"),
        ("\u{D}", "\u{240D}"), ("\u{1B}", "\u{241B}"), ("\u{1F}", "\u{241F}"), ("\u{7F}", "\u{2421}"),
        ("\u{80}", "\u{FFFD}"), ("\u{85}", "\u{FFFD}"), ("\u{9B}", "\u{FFFD}"), ("\u{9F}", "\u{FFFD}"),
        ("\u{61C}", "\u{FFFD}"), ("\u{200E}", "\u{FFFD}"), ("\u{200F}", "\u{FFFD}"),
        ("\u{2028}", "\u{FFFD}"), ("\u{2029}", "\u{FFFD}"),
        ("\u{202A}", "\u{FFFD}"), ("\u{202B}", "\u{FFFD}"), ("\u{202C}", "\u{FFFD}"),
        ("\u{202D}", "\u{FFFD}"), ("\u{202E}", "\u{FFFD}"),
        ("\u{2066}", "\u{FFFD}"), ("\u{2067}", "\u{FFFD}"), ("\u{2068}", "\u{FFFD}"), ("\u{2069}", "\u{FFFD}"),
    ]

    // MARK: - One line

    @Test func aNameIsShownOnOneLineWithItsControlsVisible() {
        #expect(UntrustedText.singleLine("plain name.txt") == "plain name.txt")
        #expect(UntrustedText.singleLine("a\nb\tc\u{7F}") == "a\u{240A}b\u{2409}c\u{2421}")
        #expect(UntrustedText.singleLine("esc\u{1B}[31m") == "esc\u{241B}[31m")
        // `invoice\u{202E}fdp.exe` would read as "invoiceexe.pdf".
        #expect(UntrustedText.singleLine("invoice\u{202E}fdp.exe") == "invoice\u{FFFD}fdp.exe")
        #expect(UntrustedText.singleLine("a\u{2066}b\u{2069}c") == "a\u{FFFD}b\u{FFFD}c")
        for (scalar, shown) in Self.hidden {
            #expect(
                UntrustedText.singleLine("x\(scalar)y") == "x\(shown)y",
                "U+\(String(scalar.unicodeScalars.first!.value, radix: 16))"
            )
            #expect(UntrustedText.isUnsafe(scalar.unicodeScalars.first!))
        }
    }

    @Test func ordinaryTextIsLeftAlone() {
        for text in ["名前 é.swift", "عربي", "emoji 😀👍🏽", "e\u{0301}", "한국어", ""] {
            #expect(UntrustedText.singleLine(text) == text)
            #expect(UntrustedText.multiLine(text) == text)
            #expect(UntrustedText.plainLine(text) == text)
        }
        // The strong right-to-left letters are text, not formatting.
        #expect(!UntrustedText.isUnsafe("\u{05D0}"))
        #expect(!UntrustedText.isUnsafe(" "))
    }

    // MARK: - Invisible characters

    /// codex-Q 10: a zero-width space, a word joiner, a soft hyphen, a tag
    /// character drew as nothing, so `re\u{200B}port.txt` read as
    /// `report.txt` in the question that trashes it — another file. A name
    /// now shows each as U+FFFD, in one line and in several.
    @Test func aNameShowsItsInvisibleCharacters() {
        let invisible: [UInt32] = [
            0x00AD, 0x034F, 0x115F, 0x17B4, 0x180B, 0x180E, 0x200B, 0x200C, 0x200D, 0x2060, 0x2064,
            0x206F, 0x3164, 0xFE00, 0xFE0F, 0xFEFF, 0xFFA0, 0xFFF0, 0x1BCA0, 0x1D173, 0xE0001,
            0xE0041, 0xE007F, 0xE0100, 0xE01EF, 0xE0FFF,
        ]
        for value in invisible {
            let scalar = Unicode.Scalar(value)!
            #expect(UntrustedText.singleLine("re\(scalar)port.txt") == "re\u{FFFD}port.txt", "U+\(String(value, radix: 16))")
            #expect(UntrustedText.multiLine("re\(scalar)port.txt") == "re\u{FFFD}port.txt", "U+\(String(value, radix: 16))")
            #expect(UntrustedText.isUnsafe(scalar))
        }
        #expect(UntrustedText.singleLine("re\u{200B}port.txt") != UntrustedText.singleLine("report.txt"))
        // Running prose keeps them: an emoji's joiner and variation selector
        // are part of how it draws.
        let family = "family 👨\u{200D}👩\u{200D}👧 ❤\u{FE0F}"
        #expect(UntrustedText.plainLine(family) == family)
        // Next to them, letters that only look blank are text.
        #expect(!UntrustedText.isUnsafe("\u{3000}") && !UntrustedText.isUnsafe("\u{00A0}"))
    }

    /// The set named in the type's comment is Unicode's own
    /// `Default_Ignorable_Code_Point`, to the code point — checked against
    /// the standard library's copy of the property, over every scalar
    /// outside the controls and separators the forms treat on their own.
    @Test func theInvisibleSetIsUnicodesDefaultIgnorableProperty() {
        var differing: [String] = []
        for value in UInt32(0)...0x10FFFF {
            guard let scalar = Unicode.Scalar(value), value >= 0xA0, value != 0x2028, value != 0x2029 else { continue }
            if UntrustedText.isUnsafe(scalar) != scalar.properties.isDefaultIgnorableCodePoint {
                differing.append("U+" + String(value, radix: 16, uppercase: true))
            }
        }
        #expect(differing.isEmpty, "\(differing.prefix(20))")
    }

    // MARK: - Prose

    /// Emoji and words whose invisible characters are part of how they
    /// draw: a commit's subject or an author's name with these must read
    /// as written.
    static let wholeProse: [(String, String)] = [
        ("heavy check mark, emoji presentation", "\u{2714}\u{FE0F}"),
        ("heart, text presentation", "\u{2764}\u{FE0E}"),
        ("family, a ZWJ sequence", "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"),
        ("keycap one", "1\u{FE0F}\u{20E3}"),
        ("keycap hash", "#\u{FE0F}\u{20E3}"),
        ("Scotland's flag", "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}"),
        ("technologist with a skin tone", "\u{1F9D1}\u{1F3FD}\u{200D}\u{1F4BB}"),
        ("rainbow flag, a joiner after a selector", "\u{1F3F3}\u{FE0F}\u{200D}\u{1F308}"),
        ("kiss, joiners after a selector", "\u{1F469}\u{200D}\u{2764}\u{FE0F}\u{200D}\u{1F48B}\u{200D}\u{1F468}"),
        ("Devanagari kssa with a joiner", "\u{0915}\u{094D}\u{200D}\u{0937}"),
        ("Devanagari kssa with a non-joiner", "\u{0915}\u{094D}\u{200C}\u{0937}"),
        ("Persian with a non-joiner", "\u{0645}\u{06CC}\u{200C}\u{062E}\u{0648}\u{0627}\u{0647}\u{0645}"),
        ("Arabic with a joiner", "\u{0644}\u{200D}\u{0627}"),
        ("Syriac with a joiner", "\u{0710}\u{200D}\u{0712}"),
        ("N'Ko with a non-joiner", "\u{07CA}\u{200C}\u{07CB}"),
        ("Bengali with a joiner after its virama", "\u{0995}\u{09CD}\u{200D}\u{09B7}"),
        ("Sinhala yansaya", "\u{0DC1}\u{0DCA}\u{200D}\u{0DBA}"),
        ("Tibetan with a joiner", "\u{0F40}\u{200D}\u{0F41}"),
        ("Myanmar with a joiner after its asat", "\u{1004}\u{103A}\u{200D}\u{1000}"),
        ("Khmer with a non-joiner after its coeng", "\u{1780}\u{17D2}\u{200C}\u{1781}"),
        ("Mongolian with a joiner", "\u{1820}\u{200D}\u{1821}"),
        ("Mongolian with its first free variation selector", "\u{1820}\u{180B}"),
        ("Mongolian with its second free variation selector", "\u{1822}\u{180C}"),
        ("Mongolian with its third free variation selector", "\u{1823}\u{180D}"),
        ("Mongolian with its fourth free variation selector", "\u{1828}\u{180F}"),
        ("Mongolian selector then joiner-free text", "\u{1820}\u{180B}\u{1821} \u{1822}"),
        ("an ideograph with its variation selector", "\u{845B}\u{E0100}"),
        ("an ideograph with a standardized variant", "\u{8279}\u{FE00}"),
    ]

    @Test func proseKeepsWhatItsEmojiAndScriptsNeed() {
        for (name, text) in Self.wholeProse {
            #expect(UntrustedText.singleLineProse(text) == text, "\(name)")
            // In running text too, which is where a subject has them.
            let subject = "Fix \(text) parser"
            #expect(UntrustedText.singleLineProse(subject) == subject, "\(name) in a subject")
            // A name still shows every one of them.
            #expect(UntrustedText.singleLine(text) != text, "\(name) as a name")
        }
        #expect(UntrustedText.singleLine("\u{2714}\u{FE0F}") == "\u{2714}\u{FFFD}")
        for text in ["名前 é.swift", "عربي", "emoji 😀👍🏽", "e\u{0301}", "한국어", ""] {
            #expect(UntrustedText.singleLineProse(text) == text)
        }
    }

    /// Each invisible character that is not part of a sequence it belongs
    /// to, by where it is, and what prose shows for the whole text.
    static let hiddenInProse: [(String, String, String)] = [
        ("a selector at the start", "\u{FE0F}ok", "\u{FFFD}ok"),
        ("a selector after an ASCII letter", "ok\u{FE0F}", "ok\u{FFFD}"),
        ("a selector after a space", "\u{2714} \u{FE0F}", "\u{2714} \u{FFFD}"),
        ("a doubled selector", "\u{2714}\u{FE0F}\u{FE0F}", "\u{2714}\u{FE0F}\u{FFFD}"),
        ("an emoji selector after an ideograph's selector", "\u{845B}\u{E0100}\u{FE0F}", "\u{845B}\u{E0100}\u{FFFD}"),
        ("an ideographic selector after an emoji", "\u{2714}\u{E0100}", "\u{2714}\u{FFFD}"),
        ("a Mongolian selector after an emoji", "\u{2714}\u{180B}", "\u{2714}\u{FFFD}"),
        ("a joiner at the start", "\u{200D}\u{1F469}", "\u{FFFD}\u{1F469}"),
        ("a joiner at the end", "\u{1F468}\u{200D}", "\u{1F468}\u{FFFD}"),
        ("a doubled joiner", "\u{1F468}\u{200D}\u{200D}\u{1F469}", "\u{1F468}\u{FFFD}\u{FFFD}\u{1F469}"),
        ("a joiner after a space", "\u{1F468} \u{200D}\u{1F469}", "\u{1F468} \u{FFFD}\u{1F469}"),
        ("a joiner before a space", "\u{0915}\u{200D} \u{0937}", "\u{0915}\u{FFFD} \u{0937}"),
        ("a joiner between ASCII letters", "re\u{200D}port", "re\u{FFFD}port"),
        ("a non-joiner between ASCII letters", "re\u{200C}port", "re\u{FFFD}port"),
        ("a joiner from ASCII to a script", "a\u{200D}\u{0915}", "a\u{FFFD}\u{0915}"),
        // codex-S: any two letters outside ASCII once kept a joiner.
        ("a joiner between accented Latin letters", "\u{E9}\u{200D}\u{E9}", "\u{E9}\u{FFFD}\u{E9}"),
        ("a non-joiner between accented Latin letters", "\u{E9}\u{200C}\u{E9}", "\u{E9}\u{FFFD}\u{E9}"),
        ("a joiner between a Latin letter and its mark", "e\u{301}\u{200D}\u{E9}", "e\u{301}\u{FFFD}\u{E9}"),
        ("a joiner between Greek letters", "\u{3B1}\u{200D}\u{3B2}", "\u{3B1}\u{FFFD}\u{3B2}"),
        ("a joiner between Cyrillic letters", "\u{430}\u{200D}\u{431}", "\u{430}\u{FFFD}\u{431}"),
        ("a joiner between Hebrew letters", "\u{5D0}\u{200D}\u{5D1}", "\u{5D0}\u{FFFD}\u{5D1}"),
        ("a joiner between kana", "\u{3042}\u{200D}\u{3044}", "\u{3042}\u{FFFD}\u{3044}"),
        ("a joiner between ideographs", "\u{6F22}\u{200D}\u{5B57}", "\u{6F22}\u{FFFD}\u{5B57}"),
        ("a joiner between Hangul syllables", "\u{D55C}\u{200D}\u{AE00}", "\u{D55C}\u{FFFD}\u{AE00}"),
        ("a joiner between Thai letters", "\u{E01}\u{200D}\u{E02}", "\u{E01}\u{FFFD}\u{E02}"),
        ("a joiner from Devanagari to Arabic", "\u{0915}\u{200D}\u{0645}", "\u{0915}\u{FFFD}\u{0645}"),
        ("a joiner from Mongolian to Tibetan", "\u{1820}\u{200D}\u{0F40}", "\u{1820}\u{FFFD}\u{0F40}"),
        ("a joiner between Arabic digits", "\u{661}\u{200D}\u{662}", "\u{661}\u{FFFD}\u{662}"),
        // codex-S: the Mongolian free variation selectors, only after a
        // Mongolian letter.
        ("a Mongolian selector at the start", "\u{180B}\u{1820}", "\u{FFFD}\u{1820}"),
        ("a Mongolian selector after an ASCII letter", "a\u{180B}", "a\u{FFFD}"),
        ("a Mongolian selector after a Devanagari letter", "\u{0915}\u{180C}", "\u{0915}\u{FFFD}"),
        ("a Mongolian selector after a Mongolian mark", "\u{18A9}\u{180D}", "\u{18A9}\u{FFFD}"),
        ("a Mongolian selector after a Mongolian digit", "\u{1810}\u{180B}", "\u{1810}\u{FFFD}"),
        ("a doubled Mongolian selector", "\u{1820}\u{180B}\u{180C}", "\u{1820}\u{180B}\u{FFFD}"),
        ("the Mongolian vowel separator", "\u{1820}\u{180E}\u{1821}", "\u{1820}\u{FFFD}\u{1821}"),
        ("an emoji selector after a Mongolian letter", "\u{1820}\u{FE0F}", "\u{1820}\u{FFFD}"),
        ("a non-joiner between emoji", "\u{1F468}\u{200C}\u{1F469}", "\u{1F468}\u{FFFD}\u{1F469}"),
        ("a joiner after a selector that was shown", "ok\u{FE0F}\u{200D}\u{1F469}", "ok\u{FFFD}\u{FFFD}\u{1F469}"),
        ("a joiner next to a Hangul filler", "\u{3164}\u{200D}\u{0915}", "\u{FFFD}\u{FFFD}\u{0915}"),
        ("a lone tag", "a\u{E0041}b", "a\u{FFFD}b"),
        ("tags after no flag", "x\u{E0067}\u{E0062}\u{E007F}", "x\u{FFFD}\u{FFFD}\u{FFFD}"),
        ("a flag's tags with no cancel tag", "\u{1F3F4}\u{E0067}\u{E0062}", "\u{1F3F4}\u{FFFD}\u{FFFD}"),
        ("a flag with only a cancel tag", "\u{1F3F4}\u{E007F}", "\u{1F3F4}\u{FFFD}"),
        ("a flag spelled in capital tags", "\u{1F3F4}\u{E0047}\u{E0042}\u{E007F}", "\u{1F3F4}\u{FFFD}\u{FFFD}\u{FFFD}"),
        ("a flag with a space in its tags", "\u{1F3F4}\u{E0067}\u{E0020}\u{E0062}\u{E007F}",
         "\u{1F3F4}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}"),
        ("a tag after a whole flag", "\u{1F3F4}\u{E0067}\u{E0062}\u{E007F}\u{E0061}",
         "\u{1F3F4}\u{E0067}\u{E0062}\u{E007F}\u{FFFD}"),
        ("a soft hyphen", "co\u{AD}operate", "co\u{FFFD}operate"),
        ("a soft hyphen between letters of a script", "\u{0915}\u{AD}\u{0937}", "\u{0915}\u{FFFD}\u{0937}"),
        ("a zero width space", "re\u{200B}port", "re\u{FFFD}port"),
        ("a word joiner", "re\u{2060}port", "re\u{FFFD}port"),
        ("an invisible plus", "a\u{2064}b", "a\u{FFFD}b"),
        ("a byte order mark", "\u{FEFF}subject", "\u{FFFD}subject"),
        ("a combining grapheme joiner", "a\u{34F}b", "a\u{FFFD}b"),
        ("a newline", "one\ntwo", "one\u{240A}two"),
        ("an escape", "esc\u{1B}[31m", "esc\u{241B}[31m"),
        ("a C1 control", "a\u{85}b", "a\u{FFFD}b"),
        ("a line separator", "one\u{2028}two", "one\u{FFFD}two"),
    ]

    @Test func proseShowsEveryInvisibleOutsideItsSequence() {
        for (name, text, shown) in Self.hiddenInProse {
            #expect(UntrustedText.singleLineProse(text) == shown, "\(name)")
        }
        // The bidirectional formatting characters are never part of a
        // sequence: `Fix \u{202E}gol` would read as "Fix log", whatever is
        // around them, between letters of a script or emoji too.
        for (scalar, _) in Self.hidden where scalar.unicodeScalars.first!.properties.isDefaultIgnorableCodePoint {
            let value = String(scalar.unicodeScalars.first!.value, radix: 16)
            #expect(UntrustedText.singleLineProse("Fix \(scalar)gol") == "Fix \u{FFFD}gol", "U+\(value)")
            #expect(UntrustedText.singleLineProse("\u{0915}\(scalar)\u{0937}") == "\u{0915}\u{FFFD}\u{0937}", "U+\(value)")
            #expect(UntrustedText.singleLineProse("\u{1F468}\(scalar)\u{1F469}") == "\u{1F468}\u{FFFD}\u{1F469}", "U+\(value)")
        }
        // A sentence spelled in tags after a flag — invisible, unless shown.
        let smuggled = "\u{1F3F4}" + "ignoreall".unicodeScalars.map { String(Unicode.Scalar($0.value + 0xE0000)!) }.joined()
            + "\u{E007F}"
        #expect(UntrustedText.singleLineProse(smuggled) == "\u{1F3F4}" + String(repeating: "\u{FFFD}", count: 10))
        // Seven tags, the longest code, is still a flag.
        let longest = "\u{1F3F4}\u{E0075}\u{E0073}\u{E0031}\u{E0032}\u{E0033}\u{E0034}\u{E0035}\u{E007F}"
        #expect(UntrustedText.singleLineProse(longest) == longest)
    }

    /// The prose form differs from a name's only by drawing a character the
    /// name shows as U+FFFD as itself: it shows no character a name would
    /// draw differently, and it never loses or adds one.
    @Test func proseOnlyKeepsWhatANameWouldReplace() {
        let samples = Self.wholeProse.map { $0.1 } + Self.hiddenInProse.map { $0.1 } + Self.hidden.map { $0.0 }
        for text in samples {
            let strict = Array(UntrustedText.singleLine(text).unicodeScalars)
            let prose = Array(UntrustedText.singleLineProse(text).unicodeScalars)
            #expect(strict.count == prose.count)
            for (named, written) in zip(strict, prose) where named != written {
                #expect(named == "\u{FFFD}" && UntrustedText.isUnsafe(written), "U+\(String(written.value, radix: 16))")
            }
        }
    }

    /// A kept selector always stands after a character that is drawn: no
    /// emoji character and no ideograph is itself default-ignorable. (Some
    /// letters are — the Hangul fillers — which is why the joiner rule
    /// checks for them itself.)
    @Test func whatProseKeepsASelectorAfterIsVisible() {
        var differing: [String] = []
        for value in UInt32(0x80)...0x10FFFF {
            guard let scalar = Unicode.Scalar(value), scalar.properties.isDefaultIgnorableCodePoint else { continue }
            if scalar.properties.isEmoji || scalar.properties.isIdeographic {
                differing.append("U+" + String(value, radix: 16, uppercase: true))
            }
        }
        #expect(differing.isEmpty, "\(differing.prefix(20))")
    }

    /// Still one line: a subject's newline and tab show as their pictures,
    /// and a joiner across the newline joins nothing.
    @Test func proseIsOneLine() {
        let subject = "Ship it \u{2714}\u{FE0F}\n\tby \u{1F9D1}\u{1F3FD}\u{200D}\u{1F4BB}\u{7}"
        #expect(UntrustedText.singleLineProse(subject)
            == "Ship it \u{2714}\u{FE0F}\u{240A}\u{2409}by \u{1F9D1}\u{1F3FD}\u{200D}\u{1F4BB}\u{2407}")
        #expect(UntrustedText.singleLineProse("\u{0915}\u{200D}\n\u{0937}") == "\u{0915}\u{FFFD}\u{240A}\u{0937}")
        #expect(UntrustedText.singleLineProse("a\u{202E}b\rc") == "a\u{FFFD}b\u{240D}c")
    }

    // MARK: - Several lines

    @Test func gitsOwnOutputKeepsItsLinesAndTabsAndNothingElse() {
        #expect(UntrustedText.multiLine("error:\n\tfile\u{1B}") == "error:\n\tfile\u{241B}")
        #expect(UntrustedText.multiLine("line one\n\tline two\u{07}") == "line one\n\tline two\u{2407}")
        // A carriage return would draw the next line over this one.
        #expect(UntrustedText.multiLine("ok\rFAKE") == "ok\u{240D}FAKE")
        for (scalar, shown) in Self.hidden where scalar != "\n" && scalar != "\t" {
            #expect(UntrustedText.multiLine("x\(scalar)y") == "x\(shown)y")
        }
    }

    // MARK: - Running text

    @Test func aReportIsOneLineOfPlainWords() {
        #expect(UntrustedText.plainLine("worker\nNeeds attention") == "worker Needs attention")
        #expect(UntrustedText.plainLine("a\u{1B}[31mb\u{7F}c\u{85}d") == "a [31mb c d")
        #expect(UntrustedText.plainLine("abc\u{202E}fed\u{2066}x\u{2069}") == "abcfedx")
        #expect(UntrustedText.plainLine("line\u{2028}two\u{2029}three") == "line two three")
        for (scalar, _) in Self.hidden {
            let plain = UntrustedText.plainLine("x\(scalar)y")
            #expect(plain == "x y" || plain == "xy", "U+\(String(scalar.unicodeScalars.first!.value, radix: 16))")
            #expect(!plain.unicodeScalars.contains(where: UntrustedText.isUnsafe))
        }
    }

    /// So a bound taken before it still holds after.
    @Test func plainTextIsNeverLongerThanTheText() {
        let text = "\u{85}\u{2028}\u{202E}\u{1B}é"
        #expect(UntrustedText.plainLine(text).utf8.count <= text.utf8.count)
        #expect(UntrustedText.plainLine(text).unicodeScalars.count <= text.unicodeScalars.count)
    }

    // MARK: - Bounds in bytes

    @Test func aBoundInBytesCutsOnAScalar() {
        #expect(UntrustedText.prefix("abc", maxBytes: 3) == "abc")
        #expect(UntrustedText.prefix("abcd", maxBytes: 3) == "abc")
        #expect(UntrustedText.prefix("aé", maxBytes: 2) == "a", "never half a scalar")
        #expect(UntrustedText.prefix("éé", maxBytes: 3) == "é")
        #expect(UntrustedText.prefix("short", maxBytes: 80) == "short")
        #expect(UntrustedText.prefix("abc", maxBytes: 0) == "")

        #expect(Self.enormousCharacter.count == 1, "one character")
        let cut = UntrustedText.prefix(Self.enormousCharacter, maxBytes: 1024)
        #expect(cut.utf8.count <= 1024 && cut.utf8.count >= 1023, "yet bounded, and filled")
        #expect(cut.unicodeScalars.first == "e")
    }

    @Test func aCStringIsReadNoFurtherThanItsBound() {
        let bytes = Array("aé€😀".utf8CString)
        bytes.withUnsafeBufferPointer { buffer in
            let pointer = buffer.baseAddress!
            #expect(UntrustedText.string(pointer, maxBytes: 100) == "aé€😀")
            #expect(UntrustedText.string(pointer, maxBytes: 10) == "aé€😀", "exactly its length")
            #expect(UntrustedText.string(pointer, maxBytes: 4) == "aé", "cut back before a split €")
            #expect(UntrustedText.string(pointer, maxBytes: 7) == "aé€", "and before a split 😀")
            #expect(UntrustedText.string(pointer, maxBytes: 0) == "")
        }
        #expect(UntrustedText.string(nil, maxBytes: 10) == nil)
        // Not UTF-8 at all: decoded, never trusted to be.
        let invalid: [CChar] = [CChar(bitPattern: 0xFF), 0x41, 0]
        invalid.withUnsafeBufferPointer { buffer in
            #expect(UntrustedText.string(buffer.baseAddress!, maxBytes: 10) == "\u{FFFD}A")
        }
    }

    /// codex-P 3: a cut read says so, so a caller never acts on the start of
    /// a link as if it were the link.
    @Test func aCutCStringSaysItWasCut() {
        let bytes = Array("aé€😀".utf8CString)
        bytes.withUnsafeBufferPointer { buffer in
            let pointer = buffer.baseAddress!
            #expect(UntrustedText.boundedString(pointer, maxBytes: 10).map { $0 == ("aé€😀", false) } == true, "whole")
            #expect(UntrustedText.boundedString(pointer, maxBytes: 100).map { $0 == ("aé€😀", false) } == true)
            #expect(UntrustedText.boundedString(pointer, maxBytes: 9).map { $0 == ("aé€", true) } == true, "one byte short")
            #expect(UntrustedText.boundedString(pointer, maxBytes: 0).map { $0 == ("", true) } == true)
        }
        let empty: [CChar] = [0]
        empty.withUnsafeBufferPointer { buffer in
            #expect(UntrustedText.boundedString(buffer.baseAddress!, maxBytes: 0).map { $0 == ("", false) } == true)
        }
        #expect(UntrustedText.boundedString(nil, maxBytes: 10) == nil)
    }

    // MARK: - Bounds in scalars

    @Test func aBoundInScalarsCountsScalarsNotCharacters() {
        #expect(UntrustedText.prefix(Self.enormousCharacter, maxScalars: 60).unicodeScalars.count == 60)
        #expect(UntrustedText.prefix("short", maxScalars: 60) == "short")
        #expect(UntrustedText.prefix("abc", maxScalars: 0) == "")
        #expect(UntrustedText.suffix("abcdef", maxScalars: 2) == "ef")
        #expect(UntrustedText.suffix("ab", maxScalars: 5) == "ab")
        #expect(UntrustedText.suffix(Self.enormousCharacter, maxScalars: 3).unicodeScalars.count == 3)

        #expect(UntrustedText.isLonger(Self.enormousCharacter, thanScalars: 60))
        #expect(!UntrustedText.isLonger("x", thanScalars: 60))
        #expect(!UntrustedText.isLonger(String(repeating: "x", count: 60), thanScalars: 60))
        #expect(UntrustedText.isLonger(String(repeating: "x", count: 61), thanScalars: 60))
    }

    @Test func anAbbreviationIsNeverLongerThanItsLimit() {
        let cut = UntrustedText.abbreviated(Self.enormousCharacter, maxScalars: 60)
        #expect(cut.unicodeScalars.count == 60 && cut.hasSuffix("…"))
        #expect(UntrustedText.abbreviated("short", maxScalars: 60) == "short")
        #expect(
            UntrustedText.abbreviated(String(repeating: "x", count: 60), maxScalars: 60).count == 60,
            "exactly the limit stays whole"
        )
    }

    /// Bound, then show: the order every view uses, so a title of megabytes
    /// costs no more than a short one, and still shows its controls.
    @Test func boundingAndShowingCompose() {
        let hostile = "\u{202E}" + String(repeating: "\n", count: 10_000)
        let shown = UntrustedText.singleLine(UntrustedText.prefix(hostile, maxBytes: 16))
        #expect(shown.hasPrefix("\u{FFFD}\u{240A}"))
        #expect(!shown.unicodeScalars.contains(where: UntrustedText.isUnsafe))
    }
}
