import AVFoundation
import Foundation

/// Records microphone audio and resamples it to 16 kHz mono Float32 for tinyasr.
final class Recorder {
    private let hardware: AudioHardwareQueue

    private let makeSession: () -> RecordingSession
    private var completedAudio: [Float] = []
    private var retries = 0
    private var deliver: (([Float]) -> Void)?
    var interrupted: Bool { retries > 0 }
    var hasSavedAudio: Bool { !completedAudio.isEmpty }

    init(makeSession: @escaping () -> RecordingSession = { MicrophoneSession() }, onStall: @escaping () -> Void) {
        self.makeSession = makeSession
        hardware = AudioHardwareQueue(recover: onStall)
    }

    private var session: RecordingSession?
    private var capture: RecordingBuffer? { session?.capture }
    var waveformSamples: [Float] { capture?.waveformSamples ?? [] }
    var hasAudio: Bool { capture?.hasAudio ?? false }
    var secondsSinceAudio: TimeInterval {
        capture.map { ProcessInfo.processInfo.systemUptime - $0.lastAudioAt } ?? 0
    }
    /// Called on the main queue when the input hardware changes mid-recording.
    var onConfigurationChange: (() -> Void)?

    static func ensureMicPermission(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            done(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { done(granted) }
            }
        default:
            done(false)
        }
    }

    func start(onChunk: (([Float]) -> Void)? = nil, completion: @escaping (Error?) -> Void) {
        guard session == nil else { return }
        retries = 0
        deliver = onChunk
        open(completion: completion)
    }

    // Drain the old converter before publishing any chunks from the next
    // device. The same live decoder receives both streams in order.
    func reconnect(completion: @escaping (Error?) -> Void) -> Bool {
        guard let previous = session, retries < 2 else { return false }
        retries += 1
        completedAudio += previous.finish(cancelled: false)
        hardware.run { previous.close() }
        open(completion: completion)
        return true
    }

    private func open(completion: @escaping (Error?) -> Void) {
        let attempt = makeSession()
        let onChunk = deliver
        session = attempt
        // Allow the input route to settle. Option-up or cancellation during
        // this delay invalidates the attempt before it touches the hardware.
        if retries == 0 {
            begin(attempt, onChunk: onChunk, completion: completion)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(retries) * 0.4) {
                guard self.session === attempt else { return }
                self.begin(attempt, onChunk: onChunk, completion: completion)
            }
        }
    }

    private func begin(_ attempt: RecordingSession, onChunk: (([Float]) -> Void)?,
                       completion: @escaping (Error?) -> Void) {
        hardware.run { [self, attempt] in
            do {
                try attempt.open(onChunk: onChunk) { [weak self, weak attempt] in
                    guard let self, let attempt else { return }
                    self.hardware.run {
                        guard attempt.isStopped else { return }
                        DispatchQueue.main.async {
                            guard self.session === attempt else { return }
                            self.onConfigurationChange?()
                        }
                    }
                }
                DispatchQueue.main.async {
                    guard self.session === attempt else { return }
                    completion(nil)
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.session === attempt else { return }
                    completion(error)
                }
            }
        }
    }

    func stop(cancelled: Bool = false) -> [Float] {
        guard let attempt = session else { return [] }
        session = nil
        let tail = attempt.finish(cancelled: cancelled)
        hardware.run { attempt.close() }
        defer {
            deliver = nil
            completedAudio = []
        }
        guard !cancelled else { return [] }
        if completedAudio.isEmpty { return tail }
        completedAudio += tail
        return completedAudio
    }
}

/// Core Audio can spin indefinitely in inputNode during device changes.
/// A stopped attempt still needs its deadline: it can block every later open.
final class AudioHardwareQueue {
    private let queue = DispatchQueue(label: "TinyDictate.microphone", qos: .userInitiated)
    private let timeout: TimeInterval
    private let recover: () -> Void

    init(timeout: TimeInterval = 8, recover: @escaping () -> Void) {
        self.timeout = timeout
        self.recover = recover
    }

    func run(_ operation: @escaping () -> Void) {
        queue.async { [self] in
            let watchdog = DispatchWorkItem(block: recover)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: watchdog)
            defer { watchdog.cancel() }
            operation()
        }
    }
}

protocol RecordingSession: AnyObject {
    var capture: RecordingBuffer? { get }
    var isStopped: Bool { get }
    func open(onChunk: (([Float]) -> Void)?, changed: @escaping () -> Void) throws
    func finish(cancelled: Bool) -> [Float]
    func close()
}

private final class MicrophoneSession: RecordingSession {
    private let lock = NSLock()
    private var ended = false
    private var buffer: RecordingBuffer?
    var capture: RecordingBuffer? { lock.withLock { buffer } }

    // Hardware queue only. Keep the original node for teardown so we never
    // ask the engine to resolve the current device again when stopping.
    private var input: AVAudioInputNode?
    // Built fresh for each recording: an engine that outlives a microphone
    // change keeps the first device's input format, and a tap in that stale
    // format raises an Objective-C exception that Swift cannot catch.
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                          sampleRate: 16_000,
                                          channels: 1,
                                          interleaved: false)!

    func finish(cancelled: Bool) -> [Float] {
        let active = lock.withLock {
            ended = true
            return buffer
        }
        return active?.finish(cancelled: cancelled) ?? []
    }

    func open(onChunk: (([Float]) -> Void)?, changed: @escaping () -> Void) throws {
        guard !lock.withLock({ ended }) else { return }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if let device = Microphones.deviceToUse() {
            do {
                try input.auAudioUnit.setDeviceID(device)
                Log.write("recording with microphone device \(device)")
            } catch {
                Log.write("could not select microphone \(device): \(error)")
            }
        }
        // The hardware input format is what AVAudioEngine compares the tap
        // format against; the node's output format can keep the previous device.
        let inFormat = input.inputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {
            throw NSError(domain: "TinyDictate", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No microphone is available"])
        }
        guard let conv = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw NSError(domain: "TinyDictate", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Cannot convert microphone format"])
        }
        // Highest-quality sample-rate conversion down to tinyasr's 16 kHz.
        conv.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        conv.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        let buffer = RecordingBuffer(converter: conv, onChunk: onChunk)
        guard lock.withLock({
            if ended { return false }
            self.buffer = buffer
            return true
        }) else { return }
        self.engine = engine
        if let reason = TinyDictateInstallTap(input, inFormat, { audio, _ in
            if let audio = audio { buffer.append(audio) }
        }) {
            throw NSError(domain: "TinyDictate", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Could not start recording: \(reason)"])
        }
        self.input = input
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
            // setDeviceID can notify while audio is still flowing.
            changed()
        }
        engine.prepare()
        guard !lock.withLock({ ended }) else { return }
        try engine.start()
    }

    var isStopped: Bool { engine?.isRunning == false }

    func close() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        input?.removeTap(onBus: 0)
        engine?.stop()
        input = nil
        engine = nil
    }
}

/// Serialize conversion, delivery and end-of-stream on one recording. The
/// callback only enqueues work and never waits for inference or the main thread.
final class RecordingBuffer {
    private let converter: AVAudioConverter
    private let onChunk: (([Float]) -> Void)?
    private let lock = NSLock()
    private var samples: [Float] = []
    private var closed = false
    private var gotAudio = false
    private var lastAudio: TimeInterval = 0
    var waveformSamples: [Float] {
        lock.withLock {
            guard ProcessInfo.processInfo.systemUptime - lastAudio < 0.1 else { return [] }
            return Array(samples.suffix(SpectrumAnalyzer.size))
        }
    }
    var hasAudio: Bool { lock.withLock { gotAudio } }
    var lastAudioAt: TimeInterval { lock.withLock { lastAudio } }

    init(converter: AVAudioConverter, onChunk: (([Float]) -> Void)?) {
        self.converter = converter
        self.onChunk = onChunk
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard !closed, buffer.frameLength > 0 else { return }
            convert(buffer)
        }
    }

    func finish(cancelled: Bool = false) -> [Float] {
        lock.withLock {
            guard !closed else { return [] }
            closed = true
            defer { samples = [] }
            guard !cancelled else { return [] }
            // Signal EOF to release audio retained by the sample-rate filter.
            convert(nil)
            return samples
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer?) {
        let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer?.frameLength ?? 0) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return }
        var fed = false
        while true {
            out.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, inputStatus in
                guard let buffer else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                guard !fed else {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                fed = true
                inputStatus.pointee = .haveData
                return buffer
            }
            if status == .error {
                Log.write("Microphone conversion failed: \(error?.code ?? -1)")
                return
            }
            guard out.frameLength > 0, let ch = out.floatChannelData?[0] else { return }
            let n = Int(out.frameLength)
            let chunk = Array(UnsafeBufferPointer(start: ch, count: n))
            samples.append(contentsOf: chunk)
            gotAudio = true
            lastAudio = ProcessInfo.processInfo.systemUptime
            onChunk?(chunk)
            if status != .haveData { return }
        }
    }
}
