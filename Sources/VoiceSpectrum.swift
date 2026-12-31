import Accelerate
import Foundation

struct VoiceSpectrum {
    static let count = 7
    static let silent = VoiceSpectrum(bands: Array(repeating: 0, count: count), volume: 0)
    let bands: [CGFloat]
    let volume: CGFloat
}

/// Runs on the HUD timer, never in the microphone callback.
final class SpectrumAnalyzer {
    static let size = 512
    // 16 kHz input, 31.25 Hz per bin. Speech bands from ~70 Hz through 7.6 kHz.
    private let edges = [2, 7, 13, 24, 42, 70, 122, 243]
    // Typical band peaks relative to broadband speech, including Hann window loss.
    private let offsets: [Float] = [-12, -9, -11, -16, -20, -23, -23.5]
    private let fft = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2))
    private let window = (0..<size).map { i in
        Float(0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(size - 1))) / Float(size)
    }
    private var real = [Float](repeating: 0, count: size)
    private var imag = [Float](repeating: 0, count: size)
    private var reference: Float = -22

    func reset() { reference = -22 }

    deinit { if let fft { vDSP_destroy_fftsetup(fft) } }

    func analyze(_ samples: [Float]) -> VoiceSpectrum {
        guard samples.count == Self.size, let fft else { return .silent }
        let power = samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(Self.size)
        let db = 10 * log10(max(power, 1e-12))
        // Track strong syllables quickly, then let the reference fall slowly.
        reference = max(-28, reference - 0.025, min(-6, db - 1))
        let volume = CGFloat(min(1, max(0, (db - max(-51, reference - 36)) / 36)))
        guard volume > 0 else { return .silent }
        for i in samples.indices {
            real[i] = samples[i] * window[i]
            imag[i] = 0
        }
        real.withUnsafeMutableBufferPointer { re in
            imag.withUnsafeMutableBufferPointer { im in
                var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                vDSP_fft_zip(fft, &split, 1, 9, FFTDirection(FFT_FORWARD))
            }
        }
        var bands = [CGFloat](repeating: 0, count: VoiceSpectrum.count)
        for i in bands.indices {
            var sum: Float = 0
            for bin in edges[i]..<edges[i + 1] {
                sum += real[bin] * real[bin] + imag[bin] * imag[bin]
            }
            let relative = 10 * log10(max(sum, 1e-12)) - reference - offsets[i]
            bands[i] = CGFloat(min(1, max(0, 1 + relative / 27))) * min(1, volume * 3)
        }
        return VoiceSpectrum(bands: bands, volume: volume)
    }
}
