import AVFoundation
import Foundation

/// Records microphone audio and resamples it to 16 kHz mono Float32 for tinyasr.
final class Recorder {
    // Built fresh for each recording: an engine that outlives a microphone
    // change keeps the first device's input format, and a tap in that stale
    // format raises an Objective-C exception that Swift cannot catch.
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                          sampleRate: 16_000,
                                          channels: 1,
                                          interleaved: false)!
    // Owned by the main thread. Each tap captures its own buffer so a late
    // callback can never append to a subsequent recording.
    private var capture: RecordingBuffer?
    var level: Float { capture?.level ?? 0 }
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

    func start(onChunk: (([Float]) -> Void)? = nil) throws {
        guard capture == nil else { return }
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
        capture = buffer
        self.engine = engine
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            // Runs on an internal queue; never tear the engine down in the handler.
            // Starting after setDeviceID posts this notification while the engine
            // keeps running and delivering audio; only a stopped engine needs recovery.
            DispatchQueue.main.async {
                guard let self = self, let engine = self.engine, !engine.isRunning else { return }
                self.onConfigurationChange?()
            }
        }
        if let reason = TinyDictateInstallTap(input, inFormat, { audio, _ in
            if let audio = audio { buffer.append(audio) }
        }) {
            _ = stop(cancelled: true)
            throw NSError(domain: "TinyDictate", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Could not start recording: \(reason)"])
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            _ = stop(cancelled: true)
            throw error
        }
    }

    func stop(cancelled: Bool = false) -> [Float] {
        guard let buffer = capture else { return [] }
        capture = nil
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        let engine = self.engine
        self.engine = nil
        // Never hold the conversion lock while AVAudioEngine stops its tap.
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        return buffer.finish(cancelled: cancelled)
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
    private var energy: Float = 0
    var level: Float { lock.withLock { energy } }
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
            let rms = sqrt(chunk.reduce(Float(0)) { $0 + $1 * $1 } / Float(n))
            let db = 20 * log10(max(rms, 1e-7))
            let normalized = min(1, max(0, (db + 55) / 45))
            energy = energy * 0.35 + normalized * 0.65
            samples.append(contentsOf: chunk)
            gotAudio = true
            lastAudio = ProcessInfo.processInfo.systemUptime
            onChunk?(chunk)
            if status != .haveData { return }
        }
    }
}
