import Foundation

/// Text rules around the cleanup model. Kept apart from the model so they can be tested without it.
enum CleanupText {
    /// The model is built for short passages. tinypar's paragraphs are kept, and a
    /// longer paragraph is split between sentences.
    static let maxWords = 300

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    /// Passages in order, each with the separator that followed it in `text`.
    static func passages(_ text: String, maxWords: Int = maxWords) -> [(text: String, separator: String)] {
        var result: [(text: String, separator: String)] = []
        for line in text.components(separatedBy: "\n") {
            if !result.isEmpty { result[result.count - 1].separator = "\n" }
            guard wordCount(line) > maxWords else { result.append((line, "")); continue }
            var current = "", count = 0
            line.enumerateSubstrings(in: line.startIndex..., options: .bySentences) { sentence, _, _, _ in
                guard let sentence else { return }
                let words = wordCount(sentence)
                if count > 0, count + words > maxWords {
                    result.append((current.trimmingCharacters(in: .whitespaces), " "))
                    current = ""
                    count = 0
                }
                current += sentence
                count += words
            }
            result.append((current.trimmingCharacters(in: .whitespaces), ""))
        }
        return result
    }

    /// A small model can lose or invent text. Anything implausible keeps the recognized words.
    static func plausible(_ cleaned: String, for raw: String) -> Bool {
        let before = normalizeWords(raw).count, after = normalizeWords(cleaned).count
        // Nothing left is right for "Um, uh." and wrong for a sentence.
        if after == 0 { return before <= 3 }
        if after > before + max(4, before / 4) { return false }
        // Corrections shorten a sentence; they do not remove most of a long passage.
        return before < 30 || after * 2 >= before
    }

    /// A passage has no line breaks. One added by the model could send a message when typed.
    static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Put back names from the personal vocabulary that the model respelled.
    static func restore(_ terms: [String], in cleaned: String, from raw: String) -> String {
        var result = cleaned
        for term in terms where contains(term, in: raw) && !contains(term, in: result) {
            let size = term.split(separator: " ").count
            let target = letters(term)
            guard target.count >= 4 else { continue }
            var words: [Range<String.Index>] = []
            result.enumerateSubstrings(in: result.startIndex..., options: .byWords) { _, range, _, _ in words.append(range) }
            var best: (range: Range<String.Index>, distance: Int)?
            for length in max(1, size - 1)...(size + 1) where length <= words.count {
                for start in 0...(words.count - length) {
                    let range = words[start].lowerBound..<words[start + length - 1].upperBound
                    let candidate = String(result[range])
                    // "Maria, no, Mario": a word that was said is not a respelling.
                    guard !contains(candidate, in: raw) else { continue }
                    let distance = editDistance(target, letters(candidate))
                    if distance <= max(1, target.count / 5), distance < best?.distance ?? .max { best = (range, distance) }
                }
            }
            if let best { result.replaceSubrange(best.range, with: term) }
        }
        return result
    }

    private static func letters(_ text: String) -> [Character] {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func contains(_ term: String, in text: String) -> Bool {
        text.range(of: "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: term) + "(?![\\p{L}\\p{N}])",
                   options: .regularExpression) != nil
    }
}
