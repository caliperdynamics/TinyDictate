// HinglishTransliteration.swift
// Devanagari -> Latin (Hinglish) transliteration for Tiny Dictate's
// "Hinglish (Romanized Hindi)" dictation language (`hi-Latn`).
//
// Ported from Cue's helper-stt/TinyASRSupport.swift (same author, GPL-3.0-or-later),
// keeping only the pure transliteration code; no TinyASR C API or helper worker
// code is included here. Word tables live in HinglishLexicon.swift (generated
// by scripts/hinglish/generate_lexicon.py from the upstream projects vendored
// under scripts/hinglish/upstream/).

import Foundation

// MARK: - Devanagari -> Latin romanizer (pure)

/// Pure, deterministic Devanagari -> readable Latin (Hinglish) transliteration.
///
/// Sources & licenses (vendored under `scripts/hinglish/upstream/`; full
/// texts in each project's LICENSE and in `THIRD_PARTY_NOTICES.md`):
/// - **OpenHinglish** (MIT, commit `0019fe84…`): `roman_hindi.tsv`,
///   `english_tts.tsv`, `brands.tsv`, `names.tsv` — merged by
///   `scripts/hinglish/generate_lexicon.py` into `Sources/HinglishLexicon.swift`.
/// - **uccharan** (Apache-2.0, commit `07a5136d…`): `romanized.tsv` — merged
///   into `Sources/HinglishLexicon.swift`.
/// - **LocalWhisper** (Apache-2.0, commit `54d4fa67…`): `glossary.txt`
///   (Devanagari tech/brand aliases such as गिटहब → GitHub, पीआर → PR, and
///   canonical ASCII casing such as github → GitHub, pr → PR) plus its nasal
///   assimilation rule (anusvara/chandrabindu before labial प/फ/ब/भ/म → `m`,
///   else `n`).
/// - **devanagari-aamhindi** (BSD-2-Clause, commit `4bd7bf10…`): Aam Hindi
///   terminal-vowel rules (word-final आ/ा → `a`, ई/ी → `i`, ऊ/ू → `u`,
///   ए/े + anusvara → `ein`) ported into the fallback below.
///
/// Lookup precedence per whitespace-delimited token (surrounding punctuation
/// stripped and preserved, danda → `.`):
/// 1. manual curated `hinglishWordOverrides` (highest priority);
/// 2. generated `HinglishLexicon.overrides` (OpenHinglish + uccharan +
///    LocalWhisper glossary, lazily parsed once);
/// 3. fallback transliteration below.
/// Afterwards, if the token's output core is ASCII letters and
/// `HinglishLexicon.canonicalCasing[lowercased]` exists, it is replaced with
/// the canonical mixed-case spelling (LocalWhisper: GitHub, ChatGPT, PR, API,
/// Claude, Antigravity, …). Pure-Latin input (no Devanagari at all) is
/// returned byte-for-byte unchanged, so casing is never forced in English.
///
/// Fallback covers independent vowels, consonants (incl. precomposed nukta
/// forms), matras, virama conjuncts (halant suppresses the inherent vowel),
/// anusvara / chandrabindu (labial-assimilated `m`/`n`) / visarga,
/// Devanagari digits, danda (`।` / `॥` -> `.`), coalescing (`aa + i/ee` ->
/// `ai`: हाई -> hai, लाइ -> lai), final-schwa deletion (पर -> par, राम ->
/// raam) and the Aam Hindi terminal rules (कैसा -> kaisa, दुनिया -> duniya,
/// जा -> ja, लड़की -> ladki, जादू -> jaadu, बोलें -> bolein, में -> mein
/// on fallback). Internal `aa` is kept (तापमान -> taapmaan). Characters
/// outside Devanagari (Latin words, digits, punctuation, spaces) are
/// preserved, so mixed Hinglish output keeps its English words. Only the
/// explicit Hinglish path calls this — Hindi mode keeps Devanagari untouched
/// and Auto/English output keeps the model's text as-is.
enum HinglishTransliteration {
    /// Convert Devanagari-script Hindi (optionally mixed with Latin words,
    /// digits and punctuation) into readable Latin-script Hinglish.
    /// Pure-Latin input is returned unchanged.
    static func romanize(_ text: String) -> String {
        DevanagariRomanizer.romanize(text)
    }
}

private enum DevanagariRomanizer {
    private enum Piece {
        /// Consonant with its inherent vowel `a` and no matra/virama.
        case inherent(String)
        /// Consonant carrying a matra or followed by virama (no inherent vowel).
        case consonant(String)
        /// Independent vowel.
        case vowel(String)
        /// Anything else (stray mark, unmapped scalar).
        case other(String)

        var text: String {
            switch self {
            case .inherent(let t), .consonant(let t), .vowel(let t), .other(let t):
                return t
            }
        }

        func withText(_ newText: String) -> Piece {
            switch self {
            case .inherent: return .inherent(newText)
            case .consonant: return .consonant(newText)
            case .vowel: return .vowel(newText)
            case .other: return .other(newText)
            }
        }
    }

    private static let independentVowels: [UInt32: String] = [
        0x0905: "a",    // अ
        0x0906: "aa",   // आ
        0x0907: "i",    // इ
        0x0908: "ee",   // ई
        0x0909: "u",    // उ
        0x090A: "oo",   // ऊ
        0x090B: "ri",   // ऋ
        0x0960: "ri",   // ॠ
        0x090C: "li",   // ऌ
        0x0961: "lee",  // ॡ
        0x090D: "e",    // ऍ
        0x090E: "e",    // ऎ
        0x090F: "e",    // ए
        0x0910: "ai",   // ऐ
        0x0911: "o",    // ऑ
        0x0912: "o",    // ऒ
        0x0913: "o",    // ओ
        0x0914: "au",   // औ
        0x0972: "a",    // ॲ
    ]

    private static let consonants: [UInt32: String] = [
        0x0915: "k",    // क
        0x0916: "kh",   // ख
        0x0917: "g",    // ग
        0x0918: "gh",   // घ
        0x0919: "ng",   // ङ
        0x091A: "ch",   // च
        0x091B: "chh",  // छ
        0x091C: "j",    // ज
        0x091D: "jh",   // झ
        0x091E: "ny",   // ञ
        0x091F: "t",    // ट
        0x0920: "th",   // ठ
        0x0921: "d",    // ड
        0x0922: "dh",   // ढ
        0x0923: "n",    // ण
        0x0924: "t",    // त
        0x0925: "th",   // थ
        0x0926: "d",    // द
        0x0927: "dh",   // ध
        0x0928: "n",    // न
        0x0929: "n",    // ऩ
        0x092A: "p",    // प
        0x092B: "ph",   // फ
        0x092C: "b",    // ब
        0x092D: "bh",   // भ
        0x092E: "m",    // म
        0x092F: "y",    // य
        0x0930: "r",    // र
        0x0931: "r",    // ऱ
        0x0932: "l",    // ल
        0x0933: "l",    // ळ
        0x0934: "l",    // ऴ
        0x0935: "v",    // व
        0x0936: "sh",   // श
        0x0937: "sh",   // ष
        0x0938: "s",    // स
        0x0939: "h",    // ह
        // Precomposed nukta forms.
        0x0958: "q",    // क़
        0x0959: "kh",   // ख़
        0x095A: "g",    // ग़
        0x095B: "z",    // ज़
        0x095C: "r",    // ड़
        0x095D: "rh",   // ढ़
        0x095E: "f",    // फ़
        0x095F: "y",    // य़
        0x0979: "r",    // ॹ (RRA)
    ]

    /// Replacements when a combining nukta (U+093C) follows a base consonant.
    private static let nuktaConsonants: [UInt32: String] = [
        0x0915: "q",    // क़
        0x0916: "kh",   // ख़
        0x0917: "g",    // ग़
        0x091C: "z",    // ज़
        0x0921: "r",    // ड़
        0x0922: "rh",   // ढ़
        0x092B: "f",    // फ़
        0x092F: "y",    // य़
    ]

    private static let matras: [UInt32: String] = [
        0x093A: "e",
        0x093B: "o",
        0x093E: "aa",   // ा
        0x093F: "i",    // ि
        0x0940: "ee",   // ी
        0x0941: "u",    // ु
        0x0942: "oo",   // ू
        0x0943: "ri",   // ृ
        0x0944: "ri",   // ॄ
        0x0945: "e",    // ॅ
        0x0946: "e",    // ॆ
        0x0947: "e",    // े
        0x0948: "ai",   // ै
        0x0949: "o",    // ॉ
        0x094A: "o",    // ॊ
        0x094B: "o",    // ो
        0x094C: "au",   // ौ
        0x094E: "o",
        0x094F: "au",
        0x0962: "li",   // ॢ
        0x0963: "lee",  // ॣ
    ]

    private static let modifiers: [UInt32: String] = [
        0x0901: "n",    // ँ chandrabindu (nasalizes; written n)
        0x0902: "n",    // ं anusvara
        0x0903: "h",    // ः visarga
        0x093C: "",     // ़ stray nukta
        0x093D: "",     // ऽ avagraha
        0x094D: "",     // ् stray virama
        0x0950: "om",   // ॐ
        0x0951: "",     // stress signs
        0x0952: "",
        0x0953: "",
        0x0954: "",
    ]

    private static let virama: UInt32 = 0x094D
    private static let nukta: UInt32 = 0x093C
    private static let chandrabindu: UInt32 = 0x0901
    private static let anusvara: UInt32 = 0x0902
    private static let danda: UInt32 = 0x0964
    private static let doubleDanda: UInt32 = 0x0965
    private static let abbreviationSign: UInt32 = 0x0970
    private static let digitZero: UInt32 = 0x0966
    private static let digitNine: UInt32 = 0x096F
    /// Labial consonants प फ ब भ म: a preceding anusvara/chandrabindu becomes
    /// `m` instead of `n` (LocalWhisper rule).
    private static let labialConsonants: Set<UInt32> = [0x092A, 0x092B, 0x092C, 0x092D, 0x092E]

    // Curated manual word-level Hinglish overrides — highest priority, applied
    // ONLY while romanizing Devanagari -> Latin (Hinglish mode; Hindi mode
    // never calls this and pure-Latin input never reaches the override path).
    // Keys are whole Devanagari tokens with surrounding punctuation stripped
    // (punctuation preserved; danda maps to "."). Lookup order in
    // `overrideValue(for:)`: this manual table > generated
    // `HinglishLexicon.overrides` (OpenHinglish + uccharan + LocalWhisper,
    // see HinglishLexicon.swift / scripts/hinglish/generate_lexicon.py)
    // > fallback transliteration. Values are common, uncontroversial Hinglish
    // spellings: English/tech loanwords as their source word, and frequent
    // Hindi words in everyday romanization.
    private static let hinglishWordOverrides: [String: String] = [
        // English / tech loanwords.
        "स्क्रीन": "screen",
        "हाईलाइट": "highlight",
        "हाइलाइट": "highlight",
        "टेम्परेचर": "temperature",
        "टेंपरेचर": "temperature",
        "टेम्प्रेचर": "temperature",
        "क्लिक": "click",
        "टाइप": "type",
        "फाइल": "file",
        "फ़ाइल": "file",
        "फोल्डर": "folder",
        "सेटिंग": "setting",
        "सेटिंग्स": "settings",
        "मेन्यू": "menu",
        "बटन": "button",
        "आइकन": "icon",
        "विंडो": "window",
        "ब्राउज़र": "browser",
        "ब्राउजर": "browser",
        "लिंक": "link",
        "डाउनलोड": "download",
        "अपलोड": "upload",
        "कॉपी": "copy",
        "पेस्ट": "paste",
        "डिलीट": "delete",
        "सर्च": "search",
        "प्रोजेक्ट": "project",
        "कोड": "code",
        "कमांड": "command",
        "टर्मिनल": "terminal",
        "स्क्रीनशॉट": "screenshot",
        "चैट": "chat",
        "मैसेज": "message",
        "ईमेल": "email",
        "वेबसाइट": "website",
        "लॉगिन": "login",
        "वीडियो": "video",
        "फोटो": "photo",
        "ऑडियो": "audio",
        "ऐप": "app",
        "डेटा": "data",
        "सर्वर": "server",
        "मोबाइल": "mobile",
        "लैपटॉप": "laptop",
        "कंप्यूटर": "computer",
        "कम्प्यूटर": "computer",
        "फंक्शन": "function",
        "पेज": "page",
        "टैब": "tab",
        "शॉर्टकट": "shortcut",
        "रिकॉर्ड": "record",
        "प्ले": "play",
        "स्टॉप": "stop",
        "स्टार्ट": "start",
        "कैंसिल": "cancel",
        "कन्फर्म": "confirm",
        "टेस्ट": "test",
        "बिल्ड": "build",
        "बग": "bug",
        "एरर": "error",
        "ब्रांच": "branch",
        "कमिट": "commit",
        "पुश": "push",
        "पुल": "pull",
        "मर्ज": "merge",
        // Frequent Hindi words -> everyday Hinglish spelling.
        "बताओ": "batao",
        "दिखाओ": "dikhao",
        "कहाँ": "kahan",
        "कहां": "kahan",
        "यहाँ": "yahan",
        "यहां": "yahan",
        "वहाँ": "wahan",
        "वहां": "wahan",
        "क्या": "kya",
        "क्यों": "kyon",
        "नहीं": "nahi",
        "मुझे": "mujhe",
        "तुम्हें": "tumhe",
        "हमें": "hamein",
        "आपको": "aapko",
        "करना": "karna",
        "होना": "hona",
        "चाहिए": "chahiye",
        "सकता": "sakta",
        "सकते": "sakte",
        "रहा": "raha",
        "रही": "rahi",
        "रहे": "rahe",
        "गया": "gaya",
        "गई": "gayi",
        "गए": "gaye",
        "दिया": "diya",
        "लिया": "liya",
        "किया": "kiya",
        "हुआ": "hua",
        "हुई": "hui",
        "हुए": "hue",
        "कोई": "koi",
        "कुछ": "kuch",
        "बहुत": "bahut",
        "अच्छा": "accha",
        "ठीक": "theek",
        "थोड़ा": "thoda",
        "ज़रा": "zara",
        "फिर": "phir",
        "अभी": "abhi",
        "अब": "ab",
        "कैसे": "kaise",
        "मतलब": "matlab",
        "वाला": "wala",
        "वाली": "wali",
        "वाले": "wale",
        // Remaining gaps not covered by the imported lexicons.
        "मैंने": "maine",
        "भारत": "bharat",
        "महान": "mahan",
        "इंतज़ार": "intezaar",
        "इंतजार": "intezaar",
        "बताएं": "bataein",
        "करें": "karein",
        "होंगे": "honge",
        // Keep the established fixture spelling "yah" (OpenHinglish's top
        // weight for यह is "yeh"; curated manual spelling wins).
        "यह": "yah",
    ]

    static func romanize(_ input: String) -> String {
        let scalars = Array(input.unicodeScalars)
        guard scalars.contains(where: { isRunScalar($0.value) || $0.value == danda || $0.value == doubleDanda }) else {
            // Pure Latin/digits/punctuation: preserve byte-for-byte.
            return input
        }
        // Whitespace-delimited tokens: try the exact-word override first
        // (punctuation stripped and re-attached, danda -> "."), otherwise
        // fall back to scalar transliteration for the whole token. Whitespace
        // between tokens is preserved byte-for-byte.
        var output = String()
        output.reserveCapacity(input.utf8.count * 2)
        var token = String()
        func flushToken() {
            guard !token.isEmpty else { return }
            output += romanizeToken(token)
            token = ""
        }
        for character in input {
            if character.isWhitespace {
                flushToken()
                output.append(character)
            } else {
                token.append(character)
            }
        }
        flushToken()
        return output
    }

    /// Character treatment for token trimming: letters/numbers/combining marks
    /// form the lookup core; punctuation and symbols (danda, ., ,, ?, !, %, …)
    /// are preserved around it.
    private static func isCoreCharacter(_ character: Character) -> Bool {
        !(character.isPunctuation || character.isSymbol || character.isWhitespace)
    }

    /// Danda / double danda / abbreviation sign inside preserved punctuation
    /// become ASCII dots (we never emit Devanagari punctuation).
    private static func latinPunctuation(_ text: String) -> String {
        var result = String()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case danda, doubleDanda, abbreviationSign:
                result += "."
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    /// Override precedence: curated manual dictionary first, then the
    /// generated lexicon (`Sources/HinglishLexicon.swift`, lazily parsed once). Exact
    /// core match; Swift String hashing/equality compares canonically, so
    /// precomposed vs combining nukta forms match across tables.
    private static func overrideValue(for core: String) -> String? {
        if let manual = hinglishWordOverrides[core] { return manual }
        return HinglishLexicon.overrides[core]
    }

    /// LocalWhisper canonical casing: applied to ASCII-letter word cores after
    /// override/fallback (including Latin tokens in a mixed-script sentence).
    /// Never called for pure-Latin input, which `romanize` returns unchanged.
    private static func applyCanonicalCasing(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let scalars = text.unicodeScalars
        let isASCIILetters = scalars.allSatisfy {
            ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122)
        }
        guard isASCIILetters else { return text }
        return HinglishLexicon.canonicalCasing[text.lowercased()] ?? text
    }

    private static func romanizeToken(_ token: String) -> String {
        let characters = Array(token)
        var start = 0
        var end = characters.count
        while start < end, !isCoreCharacter(characters[start]) { start += 1 }
        while end > start, !isCoreCharacter(characters[end - 1]) { end -= 1 }
        if start < end {
            let core = String(characters[start..<end])
            let coreOutput = overrideValue(for: core) ?? transliterateScalars(core)
            let cased = applyCanonicalCasing(coreOutput)
            let leading = String(characters[..<start])
            let trailing = String(characters[end...])
            return latinPunctuation(leading) + cased + latinPunctuation(trailing)
        }
        // Token is only punctuation/symbols (e.g. "।", "..."): map danda to "."
        // and otherwise pass through unchanged.
        return latinPunctuation(token)
    }

    /// Pure scalar transliteration fallback (no dictionary): Devanagari runs,
    /// danda, Devanagari digits, and verbatim preservation of everything else.
    private static func transliterateScalars(_ input: String) -> String {
        let scalars = Array(input.unicodeScalars)
        var output = String()
        output.reserveCapacity(input.utf8.count * 2)
        var index = 0
        while index < scalars.count {
            let value = scalars[index].value
            if isRunScalar(value) {
                var end = index + 1
                while end < scalars.count, isRunScalar(scalars[end].value) { end += 1 }
                output += transliterateRun(Array(scalars[index..<end]))
                index = end
                continue
            }
            if value == danda || value == doubleDanda {
                output += "."
                index += 1
                continue
            }
            if value >= digitZero, value <= digitNine {
                output += String(UnicodeScalar(value - digitZero + 0x30)!)
                index += 1
                continue
            }
            if value == abbreviationSign {
                output += "."
                index += 1
                continue
            }
            output.unicodeScalars.append(scalars[index])
            index += 1
        }
        return output
    }

    /// Scalars treated as one contiguous Devanagari transliteration run.
    /// Danda / double danda / abbreviation sign break runs (word boundary).
    private static func isRunScalar(_ value: UInt32) -> Bool {
        guard value >= 0x0900, value <= 0x097F else { return false }
        return value != danda && value != doubleDanda && value != abbreviationSign
    }

    private static func transliterateRun(_ scalars: [UnicodeScalar]) -> String {
        var pieces: [Piece] = []
        var index = 0
        while index < scalars.count {
            let value = scalars[index].value
            if let consonant = consonants[value] {
                var next = index + 1
                var text = consonant
                if next < scalars.count, scalars[next].value == nukta {
                    if let replaced = nuktaConsonants[value] { text = replaced }
                    next += 1
                }
                if next < scalars.count {
                    let following = scalars[next].value
                    if following == virama {
                        // Halant: no inherent vowel; next consonant attaches.
                        pieces.append(.consonant(text))
                        index = next + 1
                        continue
                    }
                    if let matra = matras[following] {
                        pieces.append(.consonant(text + matra))
                        index = next + 1
                        continue
                    }
                }
                pieces.append(.inherent(text + "a"))
                index = next
                continue
            }
            if let vowel = independentVowels[value] {
                pieces.append(.vowel(vowel))
                index += 1
                continue
            }
            if let modifier = modifiers[value] {
                if modifier.isEmpty {
                    index += 1
                    continue
                }
                // LocalWhisper nasal assimilation: anusvara/chandrabindu before
                // a labial consonant (प फ ब भ म) is `m`, otherwise `n`.
                let modifierText: String
                if value == anusvara || value == chandrabindu {
                    let nextIndex = index + 1
                    if nextIndex < scalars.count,
                       labialConsonants.contains(scalars[nextIndex].value) {
                        modifierText = "m"
                    } else {
                        modifierText = "n"
                    }
                } else {
                    modifierText = modifier
                }
                if let last = pieces.last {
                    pieces[pieces.count - 1] = last.withText(last.text + modifierText)
                } else {
                    pieces.append(.other(modifierText))
                }
                index += 1
                continue
            }
            // Unmapped scalar in the Devanagari block: pass through as-is.
            pieces.append(.other(String(scalars[index])))
            index += 1
        }

        // Coalesce `aa` + independent `i`/`ee` -> `ai` (हाई -> hai, लाइ -> lai).
        var coalesced: [Piece] = []
        var cursor = 0
        while cursor < pieces.count {
            let piece = pieces[cursor]
            if cursor + 1 < pieces.count,
               case .vowel(let vowel) = pieces[cursor + 1],
               vowel == "i" || vowel == "ee",
               piece.text.hasSuffix("aa") {
                let head = String(piece.text.dropLast(2))
                coalesced.append(piece.withText(head + "ai"))
                cursor += 2
                continue
            }
            coalesced.append(piece)
            cursor += 1
        }

        // Final-schwa deletion: a word-final inherent `a` is dropped
        // (पर -> par, राम -> raam, और -> aur, तापमान -> taapmaan).
        if let last = coalesced.last, case .inherent(let text) = last, text.hasSuffix("a") {
            let stripped = String(text.dropLast())
            if stripped.isEmpty {
                coalesced.removeLast()
            } else {
                coalesced[coalesced.count - 1] = .inherent(stripped)
            }
        }

        // Aam Hindi terminal-vowel rules (ported from devanagari-aamhindi):
        // word-final aa -> a (कैसा -> kaisa, दुनिया -> duniya, जा -> ja),
        // ee -> i (नदी -> nadi), oo -> u (जादू -> jaadu), en -> ein
        // (बोलें -> bolein; ए/े + anusvara). Internal aa stays (तापमान ->
        // taapmaan). Applied only to unlisted words that reach the fallback.
        if let last = coalesced.last {
            let text = last.text
            var shortened: String?
            if text.hasSuffix("aa") {
                shortened = String(text.dropLast(2)) + "a"
            } else if text.hasSuffix("ee") {
                shortened = String(text.dropLast(2)) + "i"
            } else if text.hasSuffix("oo") {
                shortened = String(text.dropLast(2)) + "u"
            } else if text.hasSuffix("en") {
                shortened = String(text.dropLast(2)) + "ein"
            }
            if let shortened {
                if shortened.isEmpty {
                    coalesced.removeLast()
                } else {
                    coalesced[coalesced.count - 1] = last.withText(shortened)
                }
            }
        }

        var result = ""
        result.reserveCapacity(scalars.count * 2)
        for piece in coalesced { result += piece.text }
        return result
    }
}

