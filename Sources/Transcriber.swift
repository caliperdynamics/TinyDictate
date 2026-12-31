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
        let sep = StreamTranscript.noSpaceLanguages.contains(String(lang.prefix(2)).lowercased()) ? "" : " "
        return pieces.joined(separator: sep).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Start a live session: streaming text while audio arrives, with the open
    /// sentence re-decoded in full context at pauses (beam width as for files).
    func startLive(lang: String, contextTitle: String? = nil, contextText: String? = nil,
                   contextScore: Float = 0, vocabulary: [String] = []) -> LiveStream? {
        guard let m = models else { return nil }
        var err = [CChar](repeating: 0, count: 512)
        guard let s = tinyasr_session_new(m, lang, nil, beam, 0, &err, 512) else {
            fputs("tinyasr_session_new failed: \(String(cString: err))\n", stderr)
            return nil
        }
        let title = (contextTitle?.isEmpty ?? true) ? nil : contextTitle
        let text = (contextText?.isEmpty ?? true) ? nil : contextText
        let names = vocabulary.isEmpty ? nil : vocabulary.joined(separator: "\n")
        if title != nil || text != nil || names != nil {
            tinyasr_session_set_context(s, title, text, names, contextScore)
        }
        return LiveStream(s)
    }
}

/// All bundled tinyasr models (`Resources/models/model*.tzf`): the primary
/// `model.tzf` first, then additional `model-<pack>.tzf` packs sorted by name.
/// Languages are mapped to the first loaded model that supports them.
final class TranscriberPool {
    private(set) var transcribers: [Transcriber] = []
    private(set) var modelFiles: [String] = []
    private(set) var languages: [String] = []
    private var byLanguage: [String: Transcriber] = [:]

    /// Primary model followed by extra `model-*.tzf` packs, deterministic order.
    static func modelPaths(in directory: URL) -> [URL] {
        let primary = directory.appendingPathComponent("model.tzf")
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let extras = files
            .filter { $0.lastPathComponent.hasPrefix("model-") && $0.pathExtension == "tzf" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return [primary] + extras
    }

    /// Load every available model off the caller's thread (startup calls this
    /// from a background queue). Packs that fail to load are skipped.
    init(modelDir: URL, vadPath: String, paraPath: String?, threads: UInt32, beam: UInt32) {
        for url in Self.modelPaths(in: modelDir) {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let transcriber = Transcriber(modelPath: url.path, vadPath: vadPath, paraPath: paraPath,
                                          threads: threads, beam: beam)
            let langs = transcriber.languages
            guard !langs.isEmpty else { continue }
            transcribers.append(transcriber)
            modelFiles.append(url.lastPathComponent)
            for code in langs where byLanguage[code] == nil {
                byLanguage[code] = transcriber
                if !languages.contains(code) { languages.append(code) }
            }
        }
    }

    var isReady: Bool { !transcribers.isEmpty }

    /// Transcriber serving a tinyasr model language code (first pack wins).
    func transcriber(for language: String) -> Transcriber? {
        byLanguage[language]
    }
}

/// A live tinyasr session (include/tinyasr.h): push audio, read JSON events.
final class LiveStream {
    private var session: OpaquePointer?

    init(_ session: OpaquePointer) { self.session = session }

    deinit {
        if let s = session { tinyasr_session_free(s) }
    }

    func push(_ samples: [Float]) -> [[String: Any]] {
        guard let s = session, !samples.isEmpty else { return [] }
        return samples.withUnsafeBufferPointer { buf in
            Self.events(tinyasr_session_push(s, buf.baseAddress, buf.count))
        }
    }

    /// End the audio: everything final, plus tinypar's paragraph formatting.
    func finish() -> [[String: Any]] {
        guard let s = session else { return [] }
        return Self.events(tinyasr_session_finish(s))
    }

    private static func events(_ json: UnsafePointer<CChar>?) -> [[String: Any]] {
        guard let json = json else { return [] }
        let s = String(cString: json)
        guard let data = s.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return arr
    }
}

/// Live session events as plain text: committed words, the open partial
/// (replaced on each update), and tinypar's full replacement at finish.
struct StreamTranscript {
    static let noSpaceLanguages: Set<String> = ["zh", "ja", "yue", "th", "lo", "km", "my"]

    private let noSpace: Bool
    /// Hinglish (Romanized Hindi): the session runs the Hindi model and emits
    /// Devanagari words; romanization is applied to the assembled full string
    /// at every display/final boundary so word overrides, punctuation and
    /// spacing work exactly as in the batch path.
    private let hinglish: Bool
    private var committed = ""
    private var open = ""
    private var replaced: String?

    init(lang: String, hinglish: Bool = false) {
        noSpace = Self.noSpaceLanguages.contains(String(lang.prefix(2)).lowercased())
        self.hinglish = hinglish
    }

    /// Session finish freezes the sentence. A provisional tail is never final.
    var finalText: String { localize(replaced ?? committed) }

    var text: String { localize(rawText) }

    private var rawText: String {
        if let replaced = replaced { return replaced }
        if committed.isEmpty { return open }
        if open.isEmpty { return committed }
        return committed + (noSpace ? "" : " ") + open
    }

    private func localize(_ raw: String) -> String {
        hinglish ? HinglishTransliteration.romanize(raw) : raw
    }

    mutating func apply(_ events: [[String: Any]]) {
        for event in events {
            switch event["type"] as? String {
            case "commit":
                append(event["words"] as? [[String: Any]] ?? [])
                open = ""
            case "partial":
                let words = (event["open"] as? [[String: Any]] ?? [])
                    + (event["tail"] as? [[String: Any]] ?? [])
                open = join(words)
            case "replace":
                replaced = join(event["words"] as? [[String: Any]] ?? [])
                open = ""
            default:
                break
            }
        }
    }

    private func join(_ words: [[String: Any]]) -> String {
        var out = ""
        for word in words {
            guard let t = word["text"] as? String, !t.isEmpty else { continue }
            let joins = word["join"] as? Bool ?? false
            if !out.isEmpty && !joins && !noSpace { out += " " }
            out += t
        }
        return out
    }

    private mutating func append(_ words: [[String: Any]]) {
        let piece = join(words)
        guard !piece.isEmpty else { return }
        if !committed.isEmpty && !noSpace { committed += " " }
        committed += piece
    }
}
