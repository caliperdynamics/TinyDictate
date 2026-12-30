import Darwin
import Foundation

/// Thin wrapper around the tinyasr C API (include/tinyasr.h).
final class Transcriber {
    private var models: OpaquePointer?
    private let beam: UInt32

    init(modelPath: String, vadPath: String, paraPath: String?, threads: UInt32, beam: UInt32 = 8) {
        self.beam = beam
        var err = [CChar](repeating: 0, count: 512)
        guard let m = tinyasr_load_file(modelPath, vadPath, &err, 512) else {
            fputs("tinyasr load failed: \(String(cString: err))\n", stderr)
            return
        }
        if let p = paraPath {
            if tinyasr_set_para_file(m, p, &err, 512) == 0 {
                fputs("tinypar load failed (continuing): \(String(cString: err))\n", stderr)
            }
        }
        tinyasr_set_threads(m, max(1, threads))
        models = m
    }

    deinit {
        if let m = models { tinyasr_free(m) }
    }

    var languages: [String] {
        guard let m = models else { return [] }
        return (0..<tinyasr_lang_count(m)).map { String(cString: tinyasr_lang(m, $0)) }
    }

    /// Transcribe 16 kHz mono floats. `lang` must be one code of `languages`.
    /// `contextTitle` (e.g. the focused window's title) and `contextText`
    /// (text around the caret) are handed to tinyasr's context biasing, which
    /// nudges recognition toward the names they contain.
    func transcribe(_ samples: [Float], lang: String, contextTitle: String? = nil,
                    contextText: String? = nil, contextScore: Float = 0,
                    vocabulary: [String] = []) -> String? {
        guard let m = models, !samples.isEmpty else { return nil }
        var err = [CChar](repeating: 0, count: 512)
        guard let f = tinyasr_file_new(m, lang, beam, &err, 512) else {
            fputs("tinyasr_file_new failed: \(String(cString: err))\n", stderr)
            return nil
        }
        defer { tinyasr_file_free(f) }
        let title = (contextTitle?.isEmpty ?? true) ? nil : contextTitle
        let text = (contextText?.isEmpty ?? true) ? nil : contextText
        let names = vocabulary.isEmpty ? nil : vocabulary.joined(separator: "\n")
        if title != nil || text != nil || names != nil {
            tinyasr_file_set_context(f, title, text, names, contextScore)
        }
        // Silence padding: tinyasr's VAD and end-of-turn head need a little
        // silence around a very short utterance to decode it ("Cool.", "Hi"
        // otherwise come back empty), and a trailing pause lets a finished
        // sentence close with "." instead of "...".
        let lead = [Float](repeating: 0, count: 4800)   // 0.3 s
        lead.withUnsafeBufferPointer { buf in
            tinyasr_file_push(f, buf.baseAddress, buf.count)
        }
        samples.withUnsafeBufferPointer { buf in
            tinyasr_file_push(f, buf.baseAddress, buf.count)
        }
        let tail = [Float](repeating: 0, count: 9600)   // 0.6 s
        tail.withUnsafeBufferPointer { buf in
            tinyasr_file_push(f, buf.baseAddress, buf.count)
        }
        tinyasr_file_finish(f)

        var pieces: [String] = []
        while let json = tinyasr_file_next(f) {
            let s = String(cString: json)
            guard let data = s.data(using: .utf8),
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { continue }
            for obj in arr {
                if let t = obj["text"] as? String, !t.isEmpty { pieces.append(t) }
            }
        }
        // Scripts written without spaces between words.
        let noSpace: Set<String> = ["zh", "ja", "yue", "th", "lo", "km", "my"]
        let sep = noSpace.contains(String(lang.prefix(2)).lowercased()) ? "" : " "
        return pieces.joined(separator: sep).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Real-time streaming session backed by `tinyasr_session_*`.
    /// Call `push` / `finish` from a single serial background queue.
    final class LiveSession {
        private let owner: Transcriber
        private var session: OpaquePointer?
        let lang: String

        fileprivate init?(owner: Transcriber, models: OpaquePointer, lang: String, beam: UInt32,
                          contextTitle: String?, contextText: String?, contextScore: Float, vocabulary: [String]) {
            self.owner = owner
            self.lang = lang
            var err = [CChar](repeating: 0, count: 512)
            guard let s = tinyasr_session_new(models, lang, nil, beam, 0, &err, 512) else {
                fputs("tinyasr_session_new failed: \(String(cString: err))\n", stderr)
                return nil
            }
            let title = (contextTitle?.isEmpty ?? true) ? nil : contextTitle
            let text = (contextText?.isEmpty ?? true) ? nil : contextText
            let names = vocabulary.isEmpty ? nil : vocabulary.joined(separator: "\n")
            if title != nil || text != nil || names != nil {
                tinyasr_session_set_context(s, title, text, names, contextScore)
            }
            self.session = s
        }

        deinit {
            if let s = session { tinyasr_session_free(s) }
        }

        func push(_ samples: [Float]) -> String {
            guard let s = session, !samples.isEmpty else { return "" }
            guard let raw = samples.withUnsafeBufferPointer({ buf in
                tinyasr_session_push(s, buf.baseAddress, buf.count)
            }) else { return "" }
            return Self.extractCommittedText(from: String(cString: raw), lang: lang)
        }

        func finish() -> String {
            guard let s = session else { return "" }
            defer {
                tinyasr_session_free(s)
                session = nil
            }
            var parts: [String] = []
            let tail = [Float](repeating: 0, count: 4800) // 0.3 s trailing silence
            if let rawTail = tail.withUnsafeBufferPointer({ buf in
                tinyasr_session_push(s, buf.baseAddress, buf.count)
            }) {
                let text = Self.extractCommittedText(from: String(cString: rawTail), lang: lang)
                if !text.isEmpty { parts.append(text) }
            }
            if let rawEnd = tinyasr_session_finish(s) {
                let text = Self.extractCommittedText(from: String(cString: rawEnd), lang: lang)
                if !text.isEmpty { parts.append(text) }
            }
            let sep = Self.usesSpaces(for: lang) ? " " : ""
            return parts.joined(separator: sep).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        static func usesSpaces(for lang: String) -> Bool {
            let noSpace: Set<String> = ["zh", "ja", "yue", "th", "lo", "km", "my"]
            return !noSpace.contains(String(lang.prefix(2)).lowercased())
        }

        static func extractCommittedText(from jsonString: String, lang: String) -> String {
            guard let data = jsonString.data(using: .utf8),
                  let events = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                return ""
            }
            let spaced = usesSpaces(for: lang)
            var out = ""
            for event in events {
                guard event["type"] as? String == "commit",
                      let words = event["words"] as? [[String: Any]] else { continue }
                for word in words {
                    guard let text = word["text"] as? String, !text.isEmpty else { continue }
                    let join = word["join"] as? Bool ?? false
                    if !out.isEmpty && spaced && !join && !out.hasSuffix("\n") && !out.hasSuffix(" ") && !text.hasPrefix("\n") {
                        out += " "
                    }
                    out += text
                }
            }
            return out
        }
    }

    func startLiveSession(lang: String, contextTitle: String? = nil, contextText: String? = nil,
                          contextScore: Float = 0, vocabulary: [String] = []) -> LiveSession? {
        guard let m = models else { return nil }
        return LiveSession(owner: self, models: m, lang: lang, beam: beam,
                           contextTitle: contextTitle, contextText: contextText,
                           contextScore: contextScore, vocabulary: vocabulary)
    }
}
