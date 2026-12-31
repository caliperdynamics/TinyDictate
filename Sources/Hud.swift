import AppKit
import Foundation

/// Click-through recording indicator under the menu bar.
final class RecordingHUD {
    enum Mode { case hidden, recording, transcribing }

    private var panel: NSPanel?
    private let view = HUDView(frame: NSRect(x: 0, y: 0, width: 52, height: 28))
    private var mode: Mode = .hidden
    private var timer: Timer?

    // A long-lived panel can stay assigned to a different Space or app set
    // even after orderFrontRegardless(). Create it in the current Space.
    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: view.bounds,
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered,
                        defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllApplications, .canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.contentView = view
        position(panel)
        return panel
    }

    // Use logical points on the long edge, independent of rotation and Retina scale.
    static func floatingFrame(screen: NSRect, visibleTop: CGFloat, builtIn: Bool) -> NSRect {
        let span = max(screen.width, screen.height)
        let size: NSSize
        if builtIn || span < 1920 {
            size = NSSize(width: 52, height: 28)
        } else if span < 3008 {
            size = NSSize(width: 62, height: 34)
        } else {
            size = NSSize(width: 68, height: 36)
        }
        return NSRect(x: screen.midX - size.width / 2, y: visibleTop - 4 - size.height,
                      width: size.width, height: size.height)
    }

    private func position(_ panel: NSPanel) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        if screen.safeAreaInsets.top >= 24,
           let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea,
           right.minX > left.maxX, right.width >= 42 {
            // Overlap the housing's rounded corner. Only the 42 points to
            // its right contain visible content, entirely within the menu bar.
            view.attached = true
            panel.setFrame(NSRect(x: right.minX - 14, y: right.minY,
                                  width: 56, height: right.height), display: false)
        } else {
            view.attached = false
            let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            let builtIn = id.map { CGDisplayIsBuiltin($0.uint32Value) != 0 } ?? true
            panel.setFrame(Self.floatingFrame(screen: screen.frame, visibleTop: screen.visibleFrame.maxY,
                                              builtIn: builtIn), display: false)
        }
    }

    private let analyzer = SpectrumAnalyzer()
    func update(mode: Mode, samples: [Float] = []) {
        let previous = self.mode
        self.mode = mode
        if mode != previous {
            timer?.invalidate()
            timer = nil
            if mode == .hidden {
                guard let panel else { return }
                let start = ProcessInfo.processInfo.systemUptime
                let settle = previous == .transcribing && !view.reduceMotion
                let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
                    guard let self else { timer.invalidate(); return }
                    let elapsed = ProcessInfo.processInfo.systemUptime - start
                    if settle {
                        self.view.settling = elapsed
                        self.view.advance(transcribing: true)
                    }
                    let fade = (elapsed - (settle ? 0.35 : 0)) / 0.16
                    panel.alphaValue = min(panel.alphaValue, max(0, 1 - fade))
                    if fade >= 1 {
                        timer.invalidate()
                        panel.orderOut(nil)
                        self.panel = nil
                        self.timer = nil
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                self.timer = timer
                return
            }
            if previous == .hidden {
                panel?.orderOut(nil)
                view.settling = 0
                let panel = makePanel()
                self.panel = panel
                panel.alphaValue = 0
                panel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.12
                    panel.animator().alphaValue = 1
                }
            }
            view.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if mode == .recording {
                analyzer.reset()
                view.wave = VoiceWave()
            }
            if mode == .transcribing {
                let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                    self?.view.advance(transcribing: true)
                }
                RunLoop.main.add(timer, forMode: .common)
                self.timer = timer
            }
        }
        if mode == .recording { view.advance(transcribing: false, spectrum: analyzer.analyze(samples)) }
        if mode == .transcribing { view.advance(transcribing: true) }
    }

    deinit { timer?.invalidate() }
}

/// Independent damped springs retain velocity across the transition to processing.
struct VoiceWave {
    static let count = VoiceSpectrum.count
    private static let attack: [CGFloat] = [32, 46, 38, 55, 42, 59, 50]
    private static let release: [CGFloat] = [20, 27, 21, 31, 24, 34, 29]
    private static let damping: [CGFloat] = [0.62, 0.54, 0.58, 0.50, 0.57, 0.52, 0.58]
    private static let shape: [CGFloat] = [0.67, 0.91, 0.84, 1, 0.86, 0.94, 0.72]
    private var height = [CGFloat](repeating: 0, count: count)
    private var velocity = [CGFloat](repeating: 0, count: count)
    private var average = [CGFloat](repeating: 0, count: count)
    private var lastTime: TimeInterval?
    private var processing: TimeInterval = 0
    private var stillLevel: CGFloat = 0

    mutating func advance(to time: TimeInterval, transcribing: Bool, spectrum: VoiceSpectrum = .silent) {
        let elapsed = max(0, time - (lastTime ?? time - 1.0 / 60))
        lastTime = time
        if transcribing { processing += elapsed }
        // Bound integration work after a delayed display tick.
        let dt = min(elapsed, 0.1)
        let steps = max(1, Int(ceil(dt * 240 - 0.00001)))
        let step = dt / CGFloat(steps)
        let smoothing = 1 - pow(0.77, dt * 60)
        stillLevel += (spectrum.volume - stillLevel) * smoothing
        for i in height.indices {
            let target, speed, damping: CGFloat
            if transcribing {
                let offset = CGFloat(i - 3)
                target = (0.47 + 0.29 * cos(processing * 8 - offset * 0.95)) * (1 - 0.043 * abs(offset))
                speed = 34
                damping = 0.81
            } else {
                let bands = spectrum.bands
                let onset = max(0, bands[i] - average[i])
                average[i] += smoothing * (bands[i] - average[i])
                let neighbors = bands[(i + Self.count - 1) % Self.count] + bands[(i + 1) % Self.count]
                let contrast = max(0, bands[i] + 0.23 * (2 * bands[i] - neighbors))
                let accent = onset * (0.1 + 0.25 * CGFloat(i) / 6)
                target = min(0.97, Self.shape[i] * (pow(contrast, 1.25) + accent) + 0.024 * spectrum.volume)
                let rising = target > height[i]
                speed = rising ? Self.attack[i] : Self.release[i]
                damping = rising ? Self.damping[i] : 0.84
            }
            for _ in 0..<steps {
                let force = speed * speed * (target - height[i])
                velocity[i] += (force - 2 * damping * speed * velocity[i]) * step
                height[i] += velocity[i] * step
            }
            if height[i] <= 0 || height[i] >= 1 {
                height[i] = min(1, max(0, height[i]))
                velocity[i] = 0
            }
        }
    }

    func displayAmplitude(column: Int, reduceMotion: Bool) -> CGFloat {
        if reduceMotion { return processing > 0 ? 0.55 : stillLevel * Self.shape[column] }
        return height[column]
    }
}

final class HUDView: NSView {
    var wave = VoiceWave()
    var reduceMotion = false
    var attached = false
    var settling: TimeInterval = 0
    private let colors = (0..<VoiceWave.count).map { i in
        NSColor(srgbRed: 1, green: 0.39 + CGFloat(i) * 0.069, blue: 0.22, alpha: 1)
    }

    func advance(transcribing: Bool, spectrum: VoiceSpectrum = .silent) {
        wave.advance(to: ProcessInfo.processInfo.systemUptime, transcribing: transcribing, spectrum: spectrum)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        if attached {
            // Continue the flat bottom edge and round only the new outer corner.
            var rect = bounds
            rect.origin.x -= 14
            rect.size.width += 14
            rect.size.height += 12
            NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12).fill()
        } else {
            let radius = bounds.height / 2
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }

        let center = attached ? bounds.maxX - 23 : bounds.midX
        // Scale around the center so dots stay circular even with rounded panel sizes.
        let zoom = attached ? 1 : min(bounds.width / 52, bounds.height / 28)
        for i in 0..<VoiceWave.count {
            let amplitude = wave.displayAmplitude(column: i, reduceMotion: reduceMotion)
            let t = min(1, max(0, (settling - 0.035 * Double(abs(i - 3))) / 0.25))
            let scale = 1 - t * t * (3 - 2 * t)
            let x = center + CGFloat(i - 3) * 4 * zoom
            colors[i].setFill()
            drawColumn(x: x, zoom: zoom, amplitude: amplitude * scale)
        }
    }

    // Keep one steady dot per column. Grow the next pair continuously as
    // the original waveform crosses each row, without rounding the audio.
    private func drawColumn(x: CGFloat, zoom: CGFloat, amplitude: CGFloat) {
        let width = 2.5 * zoom
        let mid = bounds.midY
        NSBezierPath(ovalIn: NSRect(x: x - width / 2, y: mid - width / 2, width: width, height: width)).fill()
        let pitch = 3 * zoom
        for row in 1...3 {
            let amount = min(1, amplitude * 3 - CGFloat(row - 1))
            if amount <= 0 { break }
            // Grow solid dots from zero area so partial rows retain their color.
            let radius = width / 2 * sqrt(amount)
            let offset = CGFloat(row) * pitch
            for y in [mid - offset, mid + offset] {
                NSBezierPath(ovalIn: NSRect(x: x - radius, y: y - radius,
                                            width: 2 * radius, height: 2 * radius)).fill()
            }
        }
    }
}
