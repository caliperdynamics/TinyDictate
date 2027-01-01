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

/// Streams live audio through a tinyasr session and types the provisional
/// words into the focused field, revising the open sentence as full-context
/// re-decodes correct it.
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
    private var inserted = ""
    private var finalizing = false
    private let continuation: Continuation
    private let caretChar: Character?
    private let currentRevision: () -> Int
    private let focus: DictationFocus
    private var aborted = false
    private var writesPaused = false

    init?(transcriber: Transcriber, lang: String, pid: pid_t, revision: Int, continuation: Continuation,
          caretChar: Character?, contextTitle: String?, contextText: String?, contextScore: Float,
          vocabulary: [String], startSite: PasteSite?, currentRevision: @escaping () -> Int,
          focus: DictationFocus,
          show: @escaping (String) -> Void = LiveTyper().show) {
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

    /// End the audio: trailing silence, session finish, final words in the
    /// field. `completion` gets the final transcript and the insertion now
    /// in the field (leading space / continuation join included).
    /// `clean` may replace the final transcript after it is in the field.
    func finish(onTranscript: ((String) -> Void)? = nil,
                clean: ((String, @escaping (String) -> Void) -> Void)? = nil,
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
                guard let clean, !final.isEmpty else { completion(final, self.inserted); return }
                clean(final) { cleaned in
                    // Typing or leaving the field meanwhile keeps the recognized text.
                    completion(self.display(cleaned) ? cleaned : final, self.inserted)
                }
            }
        }
    }

    func pauseWrites() { writesPaused = true }

    /// Cancelled dictation: undo only a verified insertion.
    func cancel() {
        lock.lock()
        closed = true
        lock.unlock()
        let mayUndo = !aborted
        aborted = true
        queue.async { self.stream = nil }
        guard mayUndo else { return }
        startSite?.undoLiveInsertion(inserted) {
            currentRevision() == revision && focus.check()
        }
    }

    /// Drop the session without touching the field (recorder failed to start).
    func discard() {
        lock.lock()
        closed = true
        lock.unlock()
        aborted = true
        queue.async { self.stream = nil }
    }

    /// User input, a click or an app switch: stop updating the field.
    func abort() { aborted = true }

    @discardableResult
    private func display(_ text: String) -> Bool {
        guard !aborted, !writesPaused else { return false }
        guard currentRevision() == revision,
              focus.check() else {
            aborted = true
            return false
        }
        let target = desired(text)
        if inserted != target {
            show(target)
            inserted = target
        }
        return true
    }

    private func desired(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        if let joined = continuation.join(revision: revision, next: text) { return joined }
        if let previous = caretChar, SmartSpacing.needsLeadingSpace(previous: previous, text: text) {
            return " " + text
        }
        return text
    }
}

/// Types at the caret with synthetic key events, rewriting only the changed
/// suffix on each update. Events carry the synthetic marker so the app's own
/// hotkey monitor ignores them.
final class LiveTyper {
    private(set) var typed = ""
    private let source = CGEventSource(stateID: .hidSystemState)
    private let deleteKey: CGKeyCode = 51
    /// Behind the key filters of other apps. A keyboard debouncer at the HID or session
    /// level keeps only the first of several quick backspaces and garbles the text.
    private static let location = CGEventTapLocation.cgAnnotatedSessionEventTap

    func show(_ target: String) {
        guard target != typed else { return }
        let old = Array(typed)
        let new = Array(target)
        var common = 0
        while common < old.count, common < new.count, old[common] == new[common] { common += 1 }
        for _ in common..<old.count { postKey(deleteKey) }
        if common < new.count { postText(String(new[common...])) }
        typed = target
    }

    private func postText(_ text: String) {
        var chunk = ""
        var units = 0
        for ch in text {
            let u = String(ch).utf16.count
            if units > 0 && units + u > 16 {
                postUnicode(chunk)
                chunk = ""
                units = 0
            }
            chunk.append(ch)
            units += u
        }
        if !chunk.isEmpty { postUnicode(chunk) }
    }

    private func postUnicode(_ text: String) {
        let units = Array(text.utf16)
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: isDown) else { continue }
            units.withUnsafeBufferPointer { buf in
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: buf.baseAddress!)
            }
            event.flags = []
            event.setIntegerValueField(.eventSourceUserData, value: HotkeyMonitor.syntheticMarker)
            event.post(tap: Self.location)
        }
    }

    private func postKey(_ key: CGKeyCode) {
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: isDown) else { continue }
            event.flags = []
            event.setIntegerValueField(.eventSourceUserData, value: HotkeyMonitor.syntheticMarker)
            event.post(tap: Self.location)
        }
    }
}
