import CryptoKit
import Foundation
import llama

/// Optional second pass over an English transcript with S1-mini by Superwhisper:
/// removes fillers and false starts and applies spoken corrections. Runs on this
/// Mac. Every failure returns the recognized text unchanged.
final class TextCleanup {
    static let language = "en"
    static let downloadSize = "484 MB"
    private static let source = URL(string: "https://huggingface.co/superwhisper/s1-mini-GGUF/resolve/34add00a48a2e5d24e5a4ee5405a99620a3a240c/s1-mini-q4_k_m.gguf")!
    private static let sha256 = "3b41ebe2502cbd03e811d5d16b022f5ab551eda58d62597d152f89535003c634"
    private static let key = "cleanUpText"
    static let modelURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("TinyDictate/Models/s1-mini-q4_k_m.gguf")

    enum Failure: LocalizedError {
        case download, checksum
        var errorDescription: String? {
            switch self {
            case .download: return "S1-mini couldn’t be downloaded. Check your connection and try again."
            case .checksum: return "The S1-mini download was damaged. Try again."
            }
        }
    }

    private let defaults: UserDefaults
    private let queue = DispatchQueue(label: "com.caliperdynamics.tinydictate.cleanup", qos: .userInitiated)
    private var model: S1Mini? // Only used on `queue`.
    private var ready = false
    private var observation: NSKeyValueObservation?
    private(set) var downloading = false

    private static weak var current: TextCleanup?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        Self.current = self
    }

    static var installed: Bool { FileManager.default.fileExists(atPath: modelURL.path) }

    var enabled: Bool {
        get { Self.installed && defaults.object(forKey: Self.key) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Self.key)
            newValue ? load() : unload()
        }
    }

    func load() {
        guard enabled, !ready else { return }
        queue.async {
            if self.model == nil {
                let started = ProcessInfo.processInfo.systemUptime
                self.model = self.makeModel()
                // The first run compiles the GPU kernels.
                _ = self.model?.normalize("um hello", until: .distantFuture)
                let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                Log.write("cleanup model loaded=\(self.model != nil) ms=\(ms)")
            }
            let loaded = self.model != nil
            DispatchQueue.main.async { self.ready = loaded && self.enabled }
        }
    }

    func unload() {
        ready = false
        queue.async { self.model = nil }
    }

    /// Metal aborts the process at exit if a context is still alive. Registered after the
    /// first context exists, so it runs before llama.cpp tears down the device.
    private static let freeAtExit: Void = {
        atexit { TextCleanup.current.map { cleanup in cleanup.queue.sync { cleanup.model = nil } } }
    }()

    private func makeModel() -> S1Mini? {
        let model = S1Mini(path: Self.modelURL.path)
        _ = Self.freeAtExit
        return model
    }

    /// Calls back on the main queue with cleaned text, or `text` itself when
    /// cleanup is off, still loading, too slow or implausible.
    func clean(_ text: String, language: String, terms: [String] = [], completion: @escaping (String) -> Void) {
        guard ready, language == Self.language, !text.isEmpty else { completion(text); return }
        let started = Date()
        // Generous next to the usual few hundred milliseconds, yet never a hang.
        let deadline = started.addingTimeInterval(3 + Double(CleanupText.wordCount(text)) / 20)
        queue.async {
            let result = self.cleanNow(text, terms: terms, until: deadline)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            Log.write("cleanup characters=\(text.count)->\(result?.count ?? -1) ms=\(ms)")
            DispatchQueue.main.async { completion(result ?? text) }
        }
    }

    private func cleanNow(_ text: String, terms: [String], until deadline: Date) -> String? {
        guard let model else { return nil }
        var output = ""
        for passage in CleanupText.passages(text) {
            var cleaned = passage.text
            if !passage.text.trimmingCharacters(in: .whitespaces).isEmpty {
                guard let result = model.normalize(passage.text, until: deadline) else { return nil }
                if CleanupText.plausible(result, for: passage.text) {
                    cleaned = CleanupText.restore(terms, in: CleanupText.singleLine(result), from: passage.text)
                } else {
                    Log.write("cleanup output rejected")
                }
            }
            output += cleaned + passage.separator
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func cleanForTesting(_ text: String, terms: [String] = []) -> String? {
        queue.sync {
            if model == nil { model = makeModel() }
            return cleanNow(text, terms: terms, until: Date().addingTimeInterval(60))
        }
    }

    /// `progress` and `completion` run on the main queue.
    func download(progress: @escaping (Double) -> Void, completion: @escaping (Error?) -> Void) {
        guard !downloading else { return }
        downloading = true
        func finish(_ error: Error?) {
            DispatchQueue.main.async {
                self.observation = nil
                self.downloading = false
                completion(error)
            }
        }
        let task = URLSession.shared.downloadTask(with: Self.source) { file, response, _ in
            guard let file, (response as? HTTPURLResponse)?.statusCode == 200 else { finish(Failure.download); return }
            do {
                // URLSession removes `file` when this handler returns.
                guard try Self.digest(file) == Self.sha256 else { throw Failure.checksum }
                let folder = Self.modelURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: Self.modelURL)
                try FileManager.default.moveItem(at: file, to: Self.modelURL)
                finish(nil)
            } catch { finish(error) }
        }
        observation = task.progress.observe(\.fractionCompleted) { value, _ in
            let fraction = value.fractionCompleted
            DispatchQueue.main.async { progress(fraction) }
        }
        task.resume()
    }

    private static func digest(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let part = try handle.read(upToCount: 1 << 22), !part.isEmpty { hash.update(data: part) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// S1-mini through the llama.cpp C API: one prompt at a time, greedy decoding.
private final class S1Mini {
    // The system prompt and control line are part of the trained input format.
    // https://huggingface.co/superwhisper/s1-mini-GGUF
    private static let prefix = """
        <|im_start|>system
        You are a text normalizer for speech-to-text transcripts. The input begins with a control line specifying the styling, structure, and context settings; clean the transcript to match those settings and output only the cleaned text.<|im_end|>
        <|im_start|>user
        [Styling: semi-formal] [Structure: prose] [Context: general]

        """
    private static let suffix = "<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
    private static let contextSize = 2048
    private static let start: Void = {
        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()
    }()

    private let model: OpaquePointer
    private let context: OpaquePointer
    private let vocab: OpaquePointer
    private let batch: OpaquePointer
    private let sampler: UnsafeMutablePointer<llama_sampler>

    init?(path: String) {
        _ = Self.start
        guard let model = llama_model_load_from_file(path, llama_model_default_params()) else { return nil }
        var params = llama_context_default_params()
        params.n_ctx = UInt32(Self.contextSize)
        params.n_batch = UInt32(Self.contextSize)
        params.n_seq_max = 1
        guard let vocab = llama_model_get_vocab(model), let context = llama_init_from_model(model, params) else {
            llama_model_free(model)
            return nil
        }
        guard let batch = llama_batch_ext_init(context), let sampler = llama_sampler_init_greedy() else {
            llama_free(context)
            llama_model_free(model)
            return nil
        }
        self.model = model
        self.vocab = vocab
        self.context = context
        self.batch = batch
        self.sampler = sampler
    }

    deinit {
        llama_sampler_free(sampler)
        llama_batch_ext_free(batch)
        llama_free(context)
        llama_model_free(model)
    }

    /// Nil on any failure, including an answer that does not end by itself.
    func normalize(_ text: String, until deadline: Date) -> String? {
        // Dictated text is never parsed for control tokens.
        let input = tokens(text, special: false)
        let prompt = tokens(Self.prefix, special: true) + input + tokens(Self.suffix, special: true)
        let limit = input.count + input.count / 2 + 16
        guard !input.isEmpty, prompt.count + limit <= Self.contextSize else { return nil }
        llama_memory_clear(llama_get_memory(context), true)
        guard decode(prompt, at: 0) else { return nil }
        var output: [UInt8] = []
        for step in 0..<limit {
            let token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocab, token) {
                return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard Date() < deadline else { return nil }
            output += piece(token)
            guard decode([token], at: prompt.count + step) else { return nil }
        }
        return nil
    }

    private func decode(_ tokens: [llama_token], at position: Int) -> Bool {
        llama_batch_ext_clear(batch)
        for (offset, token) in tokens.enumerated() {
            let index = llama_batch_ext_add_token(batch, 0, token)
            var place = llama_pos(position + offset)
            guard index >= 0, llama_batch_ext_set_pos(batch, index, &place) else { return false }
            if offset == tokens.count - 1, !llama_batch_ext_set_output_logits(batch, index, true) { return false }
        }
        return llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0
    }

    private func tokens(_ text: String, special: Bool) -> [llama_token] {
        let length = Int32(text.utf8.count)
        var result = [llama_token](repeating: 0, count: Int(length) + 8)
        let count = llama_tokenize(vocab, text, length, &result, Int32(result.count), false, special)
        return Array(result.prefix(Int(max(0, count))))
    }

    private func piece(_ token: llama_token) -> [UInt8] {
        var buffer = [CChar](repeating: 0, count: 256)
        let count = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, false)
        return buffer.prefix(Int(max(0, count))).map { UInt8(bitPattern: $0) }
    }
}
