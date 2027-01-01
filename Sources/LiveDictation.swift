import AppKit
import CoreGraphics
import Foundation

struct StreamingPreference {
    var defaults: UserDefaults = .standard
    private let key = "streamWhileSpeaking"

    var enabled: Bool {
        get { defaults.object(forKey: key) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: key) }
    }
}

/// Keeps provisional words in the preview until the full-context pass finishes.
final class LiveDictation {
    let pid: pid_t
    let revision: Int
    let startSite: PasteSite?

    private let queue = DispatchQueue(label: "com.caliperdynamics.tinydictate.live", qos: .userInteractive)
    private let lock = NSLock()
    private var closed = false
    private var stream: LiveStream?
    private var transcript: StreamTranscript
    private let show: (String) -> Void
    private var previewText = ""
    private var finalizing = false
    private let continuation: Continuation
    private let caretChar: Character?
    private let currentRevision: () -> Int
    private let focus: DictationFocus
    private var aborted = false

    init?(transcriber: Transcriber, lang: String, pid: pid_t, revision: Int, continuation: Continuation,
          caretChar: Character?, contextTitle: String?, contextText: String?, contextScore: Float,
          vocabulary: [String], startSite: PasteSite?, currentRevision: @escaping () -> Int,
          focus: DictationFocus,
          show: @escaping (String) -> Void) {
        guard let stream = transcriber.startLive(lang: lang, contextTitle: contextTitle,
                                                 contextText: contextText, contextScore: contextScore,
                                                 vocabulary: vocabulary) else { return nil }
        self.focus = focus
        self.show = show
        self.pid = pid
        self.revision = revision
        self.startSite = startSite
        self.stream = stream
        self.transcript = StreamTranscript(lang: lang)
        self.continuation = continuation
        self.caretChar = caretChar
        self.currentRevision = currentRevision
        // tinyasr's VAD and end-of-turn head need a little silence around a very short utterance.
        enqueue([Float](repeating: 0, count: 4800)) // 0.3 s
    }

    /// Audio chunks (16 kHz mono) from the recorder.
    func push(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        lock.withLock {
            guard !closed else { return }
            // Publish the chunk before finish can close the queue.
            enqueue(samples)
        }
    }

    private func enqueue(_ samples: [Float]) {
        queue.async {
            guard let stream = self.stream else { return }
            let events = stream.push(samples)
            guard !events.isEmpty else { return }
            DispatchQueue.main.async {
                // Always consume commits in FIFO order. Once Option is up,
                // skip stale preview writes and reconcile just once at EOF.
                self.transcript.apply(events)
                if !self.finalizing { self.display(self.transcript.text) }
            }
        }
    }

    /// Return one candidate for paste, including any continuation spacing.
    func finish(onTranscript: ((String) -> Void)? = nil,
                completion: @escaping (_ transcript: String, _ insertion: String) -> Void) {
        finalizing = true
        lock.withLock { closed = true }
        queue.async {
            var events: [[String: Any]] = []
            if let stream = self.stream {
                events = stream.push([Float](repeating: 0, count: 9600)) // 0.6 s trailing silence
                events.append(contentsOf: stream.finish())
                self.stream = nil
            }
            DispatchQueue.main.async {
                self.transcript.apply(events)
                let final = self.transcript.finalText
                onTranscript?(final)
                guard self.display(final) else { completion("", ""); return }
                let insertion = self.previewText
                guard !insertion.isEmpty else { completion("", ""); return }
                // Let the last correction render before dismissing the panel.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    guard !self.aborted, self.currentRevision() == self.revision,
                          self.focus.checkInsertionPoint() else { completion("", ""); return }
                    completion(final, insertion)
                }
            }
        }
    }

    func cancel() {
        lock.withLock { closed = true }
        abort()
        queue.async { self.stream = nil }
    }

    func abort() {
        aborted = true
        focus.invalidate()
    }

    @discardableResult
    private func display(_ text: String) -> Bool {
        guard !aborted else { return false }
        guard currentRevision() == revision,
              focus.check() else {
            abort()
            return false
        }
        let target = insertion(for: text)
        if previewText != target {
            show(target)
            previewText = target
        }
        return true
    }

    func insertion(for text: String) -> String {
        guard !text.isEmpty else { return "" }
        if let joined = continuation.join(revision: revision, next: text) { return joined }
        if let previous = caretChar, SmartSpacing.needsLeadingSpace(previous: previous, text: text) {
            return " " + text
        }
        return text
    }
}
