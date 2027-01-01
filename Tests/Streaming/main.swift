import AVFoundation
import ApplicationServices
import Foundation

// A separate process receives even a transcript larger than a pipe buffer.
let recoveryText = String(repeating: "hello, привіт!\n", count: 8000)
if CommandLine.arguments.dropFirst() == ["--recover-transcript"] {
    exit(Permissions.recoveredTranscript() == recoveryText ? 0 : 1)
}
let replacement = try Permissions.launchReplacement(URL(fileURLWithPath: CommandLine.arguments[0]),
                                                   transcript: recoveryText)
replacement.waitUntilExit()
precondition(replacement.terminationStatus == 0)
print("Private transcript handoff passed")

// Simulate an inputNode call that only returns after recovery. A successful
// operation on either side must disarm its own deadline.
do {
    let unblock = DispatchSemaphore(value: 0)
    var recoveries = 0
    var drained = false
    let hardware = AudioHardwareQueue(timeout: 0.1) {
        precondition(Thread.isMainThread)
        recoveries += 1
        unblock.signal()
    }
    hardware.run { precondition(!Thread.isMainThread) }
    hardware.run { precondition(unblock.wait(timeout: .now() + 3) == .success) }
    hardware.run { DispatchQueue.main.async { drained = true } }
    let deadline = Date().addingTimeInterval(2)
    while !drained && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    precondition(drained && recoveries == 1)
    print("Microphone stall recovered once, normal operations disarmed")
}

let input = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
let output = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
func recording(_ receive: @escaping ([Float]) -> Void) -> RecordingBuffer {
    let converter = AVAudioConverter(from: input, to: output)!
    converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
    converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
    return RecordingBuffer(converter: converter, onChunk: receive)
}
func pcm(_ audio: ArraySlice<Float>) -> AVAudioPCMBuffer {
    let buffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(audio.count))!
    buffer.frameLength = buffer.frameCapacity
    audio.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: audio.count) }
    return buffer
}
let raw = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
let audio = raw.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
final class TestInput: RecordingSession {
    let frames: ArraySlice<Float>?
    var isStopped = false
    var capture: RecordingBuffer?
    var changed: (() -> Void)?
    init(_ frames: ArraySlice<Float>?) { self.frames = frames }
    func open(onChunk: (([Float]) -> Void)?, changed: @escaping () -> Void) throws {
        guard let frames else { throw NSError(domain: "test", code: 1) }
        self.changed = changed
        capture = recording { onChunk?($0) }
        capture?.append(pcm(frames))
    }
    func finish(cancelled: Bool) -> [Float] { capture?.finish(cancelled: cancelled) ?? [] }
    func close() {}
}

func waitForInput(_ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(4)
    while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(condition())
}

var resumedSpeech = [Float]()
func checkReconnect(_ scenario: String) {
    let midpoint = audio.count / 2
    let first = TestInput(audio.prefix(midpoint))
    var devices = [first, TestInput(nil), TestInput(scenario == "resume" ? audio.suffix(from: midpoint) : nil)]
    let recorder = Recorder(makeSession: { devices.removeFirst() }, onStall: { preconditionFailure() })
    var streamed = [Float](), opened = false, finished = false
    recorder.start(onChunk: { streamed += $0 }) { error in
        precondition(error == nil)
        opened = true
    }
    waitForInput { opened }
    recorder.onConfigurationChange = {
        precondition(recorder.reconnect { error in
            precondition(error != nil)
            precondition(recorder.reconnect { error in
                precondition((error == nil) == (scenario == "resume"))
                precondition(!recorder.reconnect { _ in preconditionFailure() })
                finished = true
            })
        })
    }
    first.isStopped = true
    first.changed?()
    waitForInput { recorder.interrupted }
    let prefix = streamed
    precondition(!prefix.isEmpty && recorder.hasSavedAudio)
    first.changed?() // Late device notification cannot reopen an old tap.
    if scenario == "resume" || scenario == "failure" { waitForInput { finished } }
    let result = recorder.stop(cancelled: scenario == "cancel")
    if scenario == "cancel" { precondition(result.isEmpty) }
    else {
        precondition(result == streamed && result.starts(with: prefix))
        if scenario == "resume" {
            precondition(abs(result.count * 3 - audio.count) <= 6)
            resumedSpeech = result
        } else { precondition(result == prefix) }
    }
    precondition(!recorder.hasSavedAudio)
    print("Microphone reconnect passed:", scenario)
}
for scenario in ["release", "cancel", "resume", "failure"] { checkReconnect(scenario) }

var delivered = [Float]()
let capture = recording { delivered += $0 }
for i in stride(from: 0, to: audio.count, by: 1024) {
    capture.append(pcm(audio[i..<min(i+1024, audio.count)]))
}
let before = delivered.count
let samples = capture.finish()
precondition(delivered == samples && abs(samples.count * 3 - audio.count) <= 3)
capture.append(pcm(audio.prefix(1024)))
precondition(capture.finish().isEmpty && delivered == samples)
print("48 kHz capture:", samples.count, "samples delivered once, including", samples.count-before, "at EOF")

// Block an in-flight callback until stop is waiting for it.
let began = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
let finished = DispatchSemaphore(value: 0)
var blocked = true
var received = [Float]()
let racing = recording { chunk in
    if blocked {
        blocked = false
        began.signal()
        resume.wait()
    }
    received += chunk
}
DispatchQueue.global().async { racing.append(pcm(audio.prefix(4800))) }
precondition(began.wait(timeout: .now()+2) == .success)
DispatchQueue.global().async {
    let all = racing.finish()
    precondition(all.count == 1600 && all == received)
    finished.signal()
}
precondition(finished.wait(timeout: .now()+0.05) == .timedOut)
resume.signal()
precondition(finished.wait(timeout: .now()+2) == .success)
let cancelled = recording { _ in }
cancelled.append(pcm(audio.prefix(4800)))
precondition(cancelled.finish(cancelled: true).isEmpty)
print("In-flight callback, cancellation and late callback checks passed")

// AX application handles are opaque identities here. No app is queried or typed into.
let firstWindow = AXUIElementCreateApplication(41)
let secondWindow = AXUIElementCreateApplication(42)
let firstField = AXUIElementCreateApplication(43)
let secondField = AXUIElementCreateApplication(44)
typealias Destination = DictationFocus.Destination
let original = Destination(pid: 42, window: firstWindow, field: firstField, windowNumber: nil)
let otherField = Destination(pid: 42, window: firstWindow, field: secondField, windowNumber: nil)
let otherWindow = Destination(pid: 42, window: secondWindow, field: firstField, windowNumber: nil)
func testFocus() {
    var current: Destination? = original
    let focus = DictationFocus { current }
    current = Destination(pid: 42, window: AXUIElementCreateApplication(41),
                          field: AXUIElementCreateApplication(43), windowNumber: nil)
    precondition(focus.check())
    current = otherField
    RunLoop.current.run(until: Date().addingTimeInterval(0.35))
    current = original
    precondition(focus.lost && !focus.check(), "focus must stay lost after returning during a pause")
    let missing = DictationFocus { current }
    current = nil
    precondition(!missing.check())
    let unknown = DictationFocus { Destination(pid: 42, window: nil, field: nil, windowNumber: nil) }
    precondition(!unknown.check())
    current = Destination(pid: 42, window: nil, field: nil, windowNumber: 10)
    let fallback = DictationFocus { current }
    precondition(fallback.check())
    current = Destination(pid: 42, window: nil, field: nil, windowNumber: 11)
    precondition(!fallback.check())
    print("Continuous focus checks passed")
}
testFocus()

let dir = CommandLine.arguments[1]
let model = Transcriber(modelPath: dir+"/model.tzf", vadPath: dir+"/silero_vad.onnx",
                        paraPath: dir+"/tinypar.tpar", threads: 4, beam: 16)
func replay(_ scenario: String, samples: [Float]) {
    var writes = [String](), completed = false, revision = 1
    var destination = original
    let focus = DictationFocus { destination }
    let live = LiveDictation(transcriber: model, lang: "en", pid: 42, revision: revision,
        continuation: Continuation(), caretChar: nil, contextTitle: nil, contextText: nil,
        contextScore: 0, vocabulary: [], startSite: nil, currentRevision: { revision },
        focus: focus, show: { precondition(!completed); writes.append($0) })!
    let split = ["visible preview", "pane change", "switch back"].contains(scenario) ? samples.count / 2 : 0
    if split > 0 {
        live.push(Array(samples.prefix(split)))
        let limit = Date().addingTimeInterval(5)
        while writes.isEmpty && Date() < limit { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        precondition(!writes.isEmpty)
    }
    let preview = writes
    if scenario == "switch back" {
        destination = otherField
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        destination = original
    }
    for i in stride(from: split, to: samples.count, by: 341) {
        live.push(Array(samples[i..<min(i+341, samples.count)]))
    }
    // Release before the main queue can display the remaining partial events.
    var recognized = ""
    live.finish(onTranscript: { recognized = $0 }) { text, insertion in
        precondition(!completed)
        if scenario == "focus" { precondition(recognized.lowercased().contains("dictation")) }
        if ["normal", "visible preview", "reconnected"].contains(scenario) {
            precondition(text.lowercased().contains("dictation") && insertion == text && writes == preview + [text])
        } else {
            precondition(writes == preview && text.isEmpty && insertion.isEmpty)
        }
        completed = true
    }
    if scenario == "typing" { revision += 1 }
    if scenario == "focus" {
        destination = Destination(pid: 99, window: firstWindow, field: firstField, windowNumber: nil)
    }
    if scenario == "window" { destination = otherWindow }
    if scenario == "pane change" { destination = otherField }
    if scenario == "cancel" { live.cancel() }
    let limit = Date().addingTimeInterval(15)
    while !completed && Date() < limit { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    precondition(completed)
    print("Queued release passed:", scenario)
}
for scenario in ["normal", "visible preview", "typing", "focus", "window", "pane change", "switch back", "cancel"] {
    replay(scenario, samples: samples)
}
replay("reconnected", samples: resumedSpeech)

func replayCleanup(_ scenario: String, answer: String) {
    var writes = [String](), revision = 1, destination = original, result: (text: String, insertion: String)?
    let live = LiveDictation(transcriber: model, lang: "en", pid: 42, revision: revision,
        continuation: Continuation(), caretChar: "x", contextTitle: nil, contextText: nil,
        contextScore: 0, vocabulary: [], startSite: nil, currentRevision: { revision },
        focus: DictationFocus { destination }, show: { writes.append($0) })!
    live.push(samples)
    var recognized = ""
    live.finish(clean: { text, done in
        recognized = text
        precondition(writes.last == " " + text, "recognized text is in the field before cleanup")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            if scenario == "typing" { revision += 1 }
            if scenario == "pane change" { destination = otherField }
            done(answer)
        }
    }) { result = ($0, $1) }
    let limit = Date().addingTimeInterval(15)
    while result == nil && Date() < limit { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    let kept = scenario != "cleaned"
    precondition(result!.text == (kept ? recognized : answer))
    precondition(result!.insertion == (kept || !answer.isEmpty ? " " + result!.text : "") && writes.last == result!.insertion)
    print("Cleanup after release passed:", scenario)
}
replayCleanup("cleaned", answer: "Hello.")
replayCleanup("cleaned", answer: "")
replayCleanup("typing", answer: "Hello.")
replayCleanup("pane change", answer: "Hello.")
let recoveredBatch = model.transcribe(resumedSpeech, lang: "en")?.lowercased() ?? ""
precondition(recoveredBatch.contains("hello") && recoveredBatch.contains("dictation"))

var transcript = StreamTranscript(lang: "en")
transcript.apply([["type":"partial", "tail":[["text":"Versal"]]]])
precondition(transcript.finalText.isEmpty)
transcript.apply([["type":"commit","words":[["text":"Vercel."]]]])
precondition(transcript.finalText == "Vercel.")
transcript.apply([["type":"replace","words":[["text":"Vercel."],["text":"\n\n","join":true],["text":"Next.","join":true]]]])
precondition(transcript.finalText == "Vercel.\n\nNext.")
print("Final correction and paragraph replacement passed")

func checkStreamingPreference() {
    let suite = "TinyDictate.Test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let preference = StreamingPreference(defaults: defaults)
    precondition(preference.enabled)
    preference.enabled.toggle()
    precondition(!StreamingPreference(defaults: UserDefaults(suiteName: suite)!).enabled)
    let batch = model.transcribe(samples, lang: "en")
    precondition(batch?.lowercased().contains("dictation") == true)
    preference.enabled.toggle()
    precondition(StreamingPreference(defaults: defaults).enabled)
}
checkStreamingPreference()
print("Streaming default, opt-out, batch decode and re-enable passed")

var wave = VoiceWave()
wave.advance(to: 0, transcribing: false)
wave.advance(to: 0.2, transcribing: true)
let columns = (0..<VoiceWave.count).map { wave.displayAmplitude(column: $0, reduceMotion: false) }
let still = wave.displayAmplitude(column: 3, reduceMotion: true)
wave.advance(to: 2, transcribing: true)
for i in columns.indices {
    let next = wave.displayAmplitude(column: i, reduceMotion: false)
    precondition(columns[i] > 0 && next > 0 && next != columns[i])
    precondition(wave.displayAmplitude(column: i, reduceMotion: true) == still)
}
print("All seven processing columns remain visible, with Reduce Motion support")

let analyzer = SpectrumAnalyzer()
for (index, bin) in [5, 10, 18, 32, 55, 95, 170].enumerated() {
    let tone = (0..<SpectrumAnalyzer.size).map { i in
        Float(0.12 * sin(2 * Double.pi * Double(bin * i) / Double(SpectrumAnalyzer.size)))
    }
    let spectrum = analyzer.analyze(tone)
    precondition(spectrum.bands[index] > 0.7)
    precondition(spectrum.bands.filter { $0 > 0.1 }.count == 1)
    var liveWave = VoiceWave()
    for frame in 0..<60 {
        liveWave.advance(to: Double(frame) / 60, transcribing: false, spectrum: frame < 12 ? spectrum : .silent)
        for column in 0..<VoiceWave.count {
            let value = liveWave.displayAmplitude(column: column, reduceMotion: false)
            precondition((0...1).contains(value))
            if frame == 10 { precondition(column == index ? value > 0.45 : value < 0.1) }
            if frame == 59 { precondition(value < 0.001) }
        }
    }
}
precondition(analyzer.analyze(Array(repeating: 0, count: SpectrumAnalyzer.size)).volume == 0)
print("All seven speech bands respond independently and settle in silence")

for (width, height, builtIn, expectedWidth, expectedHeight) in [
    (3840, 2160, true, 52, 28), (1680, 1050, false, 52, 28),
    (1920, 1080, false, 62, 34), (1440, 2560, false, 62, 34),
    (3008, 1692, false, 68, 36), (5120, 2160, false, 68, 36)
] {
    let screen = CGRect(x: -width, y: -240, width: width, height: height)
    let top = screen.maxY - 24
    let frame = RecordingHUD.floatingFrame(screen: screen, visibleTop: top, builtIn: builtIn)
    precondition(frame.size == CGSize(width: expectedWidth, height: expectedHeight))
    precondition(frame.midX == screen.midX && frame.maxY == top - 4)
}
print("HUD sizing, centering and menu bar clearance passed")
