import Darwin
import Foundation

/// Preview state of a streaming session after one update.
struct LiveUpdate: Equatable {
    /// Words the session has frozen (final).
    var committed: String
    /// Words still in flight; replaces the previous pending text.
    var pending: String
    /// Separator between words: " " for spaced scripts, "" for CJK/Thai and friends.
    var separator: String
    var isFinal: Bool
}

/// Thin wrapper around tinyasr's streaming session API (`tinyasr_session_*`).
///
/// The session emits `commit` (final words, appended), `partial` (open + tail
/// words, replacing the previous partial), `eou` (end-of-turn head) and, at
/// finish, `replace` (tinypar paragraphs replacing all committed words).
///
/// Not thread-safe: create, push, finish/free and cancel on one serial queue,
/// and only while the owning `Transcriber`'s models stay loaded.
final class LiveSession {
    private struct Word {
        let text: String
        let join: Bool
    }

    private var handle: OpaquePointer?
    private var committedWords: [Word] = []
    private var committedText = ""
    private var pendingText = ""
    private var finished = false
    private let noSpace: Bool
    let separator: String

    /// `models` is the pointer owned by `Transcriber`; it must outlive the session.
    /// `beam` is the width of the full-context re-decodes at pauses and at finish
    /// (streaming text itself is always greedy).
    init?(models: OpaquePointer, lang: String, beam: UInt32 = 4, lowCPU: Bool = false) {
        var err = [CChar](repeating: 0, count: 512)
        guard let s = tinyasr_session_new(models, lang, nil, beam, lowCPU ? 1 : 0, &err, 512) else {
            fputs("tinyasr_session_new failed: \(String(cString: err))\n", stderr)
            return nil
        }
        handle = s
        let base = String(lang.prefix(2)).lowercased()
        noSpace = ["zh", "ja", "yue", "th", "lo", "km", "my"].contains(base)
        separator = noSpace ? "" : " "
    }

    deinit {
        if let handle { tinyasr_session_free(handle) }
    }

    /// Biases full-context re-decodes toward names in the focused window title,
    /// the text before the caret and the personal vocabulary.
    func setContext(title: String?, text: String?, vocabulary: [String], score: Float = 0) {
        guard let handle else { return }
        let title = (title?.isEmpty ?? true) ? nil : title
        let text = (text?.isEmpty ?? true) ? nil : text
        let names = vocabulary.isEmpty ? nil : vocabulary.joined(separator: "\n")
        tinyasr_session_set_context(handle, title, text, names, score)
    }

    /// Feeds 16 kHz mono audio; returns the updated preview.
    func push(_ samples: [Float]) -> LiveUpdate {
        guard let handle, !finished, !samples.isEmpty else { return snapshot(isFinal: finished) }
        let json = samples.withUnsafeBufferPointer { buffer in
            tinyasr_session_push(handle, buffer.baseAddress, buffer.count)
        }
        ingest(json)
        return snapshot(isFinal: false)
    }

    /// Ends the audio and returns the final text (with tinypar paragraphs when
    /// there is more than one). Frees the session.
    func finish() -> LiveUpdate {
        guard let handle, !finished else { return snapshot(isFinal: true) }
        ingest(tinyasr_session_finish(handle))
        finished = true
        pendingText = ""
        tinyasr_session_free(handle)
        self.handle = nil
        return snapshot(isFinal: true)
    }

    /// Ends a preview-only session without decoding the finish pass. Frees it.
    func cancel() {
        if let handle { tinyasr_session_free(handle) }
        handle = nil
        finished = true
        pendingText = ""
    }

    private func snapshot(isFinal: Bool) -> LiveUpdate {
        LiveUpdate(committed: committedText, pending: pendingText, separator: separator, isFinal: isFinal)
    }

    private func ingest(_ json: UnsafePointer<CChar>?) {
        guard let json else { return }
        let data = Data(bytes: json, count: strlen(json))
        guard let events = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        for event in events {
            switch event["type"] as? String {
            case "commit":
                let words = parseWords(event["words"])
                guard !words.isEmpty else { continue }
                committedWords += words
                committedText = join(committedWords)
            case "replace":
                committedWords = parseWords(event["words"])
                committedText = join(committedWords)
            case "partial":
                pendingText = join(parseWords(event["open"]) + parseWords(event["tail"]))
            default:
                break   // "eou" is informational for now
            }
        }
    }

    private func parseWords(_ value: Any?) -> [Word] {
        guard let array = value as? [[String: Any]] else { return [] }
        return array.compactMap { object in
            guard let text = object["text"] as? String else { return nil }
            return Word(text: text, join: object["join"] as? Bool ?? false)
        }
    }

    /// Joins words using tinyasr's `join` flag (no space before a joined word,
    /// e.g. Chinese characters or Khmer syllables) and the language's spacing rule.
    private func join(_ words: [Word]) -> String {
        var out = ""
        out.reserveCapacity(words.reduce(0) { $0 + $1.text.count + 1 })
        for (index, word) in words.enumerated() {
            if index > 0, !word.join, !noSpace,
               !word.text.hasPrefix("\n"), !word.text.hasPrefix("\r") {
                out += " "
            }
            out += word.text
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
