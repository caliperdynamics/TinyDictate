import AppKit
import Foundation

/// Click-through recording indicator: notch island, notch-side tab, capsule or hidden,
/// with an optional live transcript while speaking.
final class RecordingHUD {
    enum Mode { case hidden, recording, transcribing }

    private let panel: NSPanel
    private let view: HUDView
    private var mode: Mode = .hidden
    private var timer: Timer?
    private var committed = ""
    private var pending = ""
    private var separator = " "
    private var currentLayout: HUDLayout?
    private var lastLogged = ""

    // Notch Island morph state. The panel stays at its expanded canvas frame
    // while the drawn shape and live text animate at 60 fps inside it.
    private var islandProgress: CGFloat = 0
    private var islandTarget: CGFloat = 0
    private var animTimer: Timer?
    private var animFrom: CGFloat = 0
    private var animTo: CGFloat = 0
    private var animStart: TimeInterval = 0
    private var animDuration: TimeInterval = 0
    private var pendingHide = false
    private static let expandDuration: TimeInterval = 0.22
    private static let collapseDuration: TimeInterval = 0.17

    private var settings: HUDSettings { .shared }

    init() {
        let size = NSSize(width: 52, height: 28)
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered,
                        defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        view = HUDView(frame: NSRect(origin: .zero, size: size))
        panel.contentView = view
    }

    deinit {
        timer?.invalidate()
        animTimer?.invalidate()
    }

    /// Feeds the current microphone level (0...1) and mode; call from main thread.
    func update(mode: Mode, level: CGFloat) {
        let previous = self.mode
        self.mode = mode
        if mode == .hidden {
            guard previous != .hidden || panel.isVisible || animTimer != nil else { return }
            timer?.invalidate()
            timer = nil
            requestHide()
            return
        }
        pendingHide = false
        view.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if previous != mode {
            timer?.invalidate()
            timer = nil
            if mode == .recording { view.wave = VoiceWave() }
            if mode == .transcribing {
                let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                    self?.view.advance(transcribing: true, level: 0)
                }
                RunLoop.main.add(timer, forMode: .common)
                self.timer = timer
            }
        }
        if previous == .hidden {
            // Fresh dictation starts from the compact tab.
            stopIslandAnimation()
            islandProgress = 0
            islandTarget = 0
        }
        applyLayout()
        guard currentLayout != nil else {
            view.advance(transcribing: mode == .transcribing, level: level)
            return
        }
        if !panel.isVisible {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        }
        view.advance(transcribing: mode == .transcribing, level: level)
    }

    /// Updates the live transcript while recording (main thread). Empty strings collapse the island.
    func setPreview(committed: String, pending: String, separator: String = " ") {
        guard mode != .hidden else { return }
        guard committed != self.committed || pending != self.pending || separator != self.separator else { return }
        self.committed = committed
        self.pending = pending
        self.separator = separator
        applyLayout()
        view.setPreview(committed: committed, pending: pending, separator: separator)
    }

    /// Clears any live transcript immediately (used when starting or cancelling a dictation).
    func clearPreview() {
        guard !committed.isEmpty || !pending.isEmpty else { return }
        committed = ""
        pending = ""
        view.setPreview(committed: "", pending: "", separator: separator)
        if mode != .hidden { applyLayout() }
    }

    /// Re-applies preferences after a menu choice changes.
    func reloadPreferences() {
        guard mode != .hidden else { return }
        view.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        applyLayout()
        if currentLayout != nil && !panel.isVisible {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        }
        view.refreshPreview()
    }

    private func logLayout(_ description: String) {
        guard description != lastLogged else { return }
        lastLogged = description
        Log.write("hud \(description)")
    }

    /// Asks the HUD to disappear. For Notch Island with live text the shape
    /// contracts back into the notch before the panel is ordered out.
    private func requestHide() {
        pendingHide = true
        islandTarget = 0
        guard currentLayout?.placement == .notchIsland,
              !view.reduceMotion, islandProgress > 0.001 else {
            completeHide()
            return
        }
        if animTimer == nil || animTo != 0 {
            startIslandAnimation(to: 0)
        }
    }

    private func completeHide() {
        pendingHide = false
        stopIslandAnimation()
        timer?.invalidate()
        timer = nil
        panel.orderOut(nil)
        panel.alphaValue = 1
        islandProgress = 0
        islandTarget = 0
        currentLayout = nil
        committed = ""
        pending = ""
        separator = " "
        view.layout = nil
        view.placeholder = nil
        view.setPreview(committed: "", pending: "", separator: " ")
        view.needsDisplay = true
    }

    private func stopIslandAnimation() {
        animTimer?.invalidate()
        animTimer = nil
    }

    private func startIslandAnimation(to target: CGFloat) {
        let from = islandProgress
        let distance = abs(target - from)
        islandTarget = target
        guard distance > 0.0005 else { return }
        let base = target > from ? Self.expandDuration : Self.collapseDuration
        animTimer?.invalidate()
        animFrom = from
        animTo = target
        animStart = ProcessInfo.processInfo.systemUptime
        animDuration = max(0.06, base * min(1, distance))
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.stepIslandAnimation()
        }
        RunLoop.main.add(timer, forMode: .common)
        animTimer = timer
    }

    private func stepIslandAnimation() {
        guard animTimer != nil else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - animStart
        let raw = animDuration > 0 ? min(1, max(0, elapsed / animDuration)) : 1
        let eased = 1 - pow(1 - raw, 3)
        islandProgress = animFrom + (animTo - animFrom) * eased
        if raw >= 1 {
            animTimer?.invalidate()
            animTimer = nil
            islandProgress = animTo
            if pendingHide && mode == .hidden && islandProgress <= 0.001 {
                completeHide()
                return
            }
        }
        applyLayout()
    }

    /// Whether any live transcript words are currently displayable.
    private var hasPreviewText: Bool {
        settings.liveTranscript != .off
            && !(committed.isEmpty && (pending.isEmpty || !settings.pendingWordsDimmed))
    }

    /// Prompt shown in the text area when there is no transcript to display yet:
    /// "Speak…" while recording, "Transcribing…" while the final pass runs.
    private var placeholderText: String? {
        switch mode {
        case .hidden: return nil
        case .recording: return hasPreviewText ? nil : "Speak…"
        case .transcribing: return "Transcribing…"
        }
    }

    private func applyLayout() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let hasText = hasPreviewText
        let choice = settings.indicator
        guard let placement = HUDLayout.placement(for: choice, screen: screen) else {
            logLayout("\(choice.rawValue) -> hidden")
            stopIslandAnimation()
            currentLayout = nil
            panel.orderOut(nil)
            return
        }
        // Keep the current prompt/text while collapsing so it fades out with the
        // shape instead of vanishing on the first frame.
        if let placeholder = placeholderText {
            view.placeholder = placeholder
        } else if mode != .hidden {
            view.placeholder = nil
        }
        if placement == .notchIsland {
            // A dictation always expands the island from the notch: the prompt
            // ("Speak…" / "Transcribing…") occupies the text area until live words
            // arrive, even with Live Transcript switched off.
            let target: CGFloat = mode != .hidden ? 1 : 0
            islandTarget = target
            if view.reduceMotion {
                stopIslandAnimation()
                islandProgress = target
            } else if islandProgress != target {
                if animTimer == nil || animTo != target {
                    startIslandAnimation(to: target)
                }
            }
            let showText = mode != .hidden || islandProgress > 0.001
            guard let layout = HUDLayout.make(choice: choice, screen: screen, liveText: showText,
                                              lines: settings.liveLines,
                                              progress: islandProgress) else {
                currentLayout = nil
                panel.orderOut(nil)
                return
            }
            logLayout("\(choice.rawValue) -> \(layout.placement) text=\(hasText) frame=\(layout.frame)")
            currentLayout = layout
            view.layout = layout
            if panel.frame != layout.frame { panel.setFrame(layout.frame, display: true) }
            return
        }
        // Notch Side and Capsule keep their immediate layout behavior.
        stopIslandAnimation()
        islandProgress = 0
        islandTarget = 0
        let showText = mode != .hidden || hasText
        guard let layout = HUDLayout.make(choice: choice, screen: screen, liveText: showText,
                                          lines: settings.liveLines, progress: 1) else {
            currentLayout = nil
            panel.orderOut(nil)
            return
        }
        logLayout("\(choice.rawValue) -> \(layout.placement) text=\(hasText) frame=\(layout.frame)")
        currentLayout = layout
        view.layout = layout
        if panel.frame != layout.frame { panel.setFrame(layout.frame, display: true) }
    }
}

/// A short history of voice energy. Sample by elapsed time so the wave moves
/// at the same speed even when the main run loop misses a frame.
struct VoiceWave {
    static let count = 7
    private var samples = [CGFloat](repeating: 0, count: count)
    private var lastTime: TimeInterval?
    private var fraction: CGFloat = 0
    private(set) var energy: CGFloat = 0
    private(set) var processing: CGFloat = 0

    mutating func advance(to time: TimeInterval, transcribing: Bool, level: CGFloat) {
        let dt = max(0, time - (lastTime ?? time - 1.0 / 60))
        lastTime = time
        if transcribing {
            processing += dt
            return
        }
        // Suppress room tone, with a fast attack and a softer decay.
        let target = min(1, max(0, (level - 0.10) / 0.78))
        energy += (target - energy) * (1 - exp(-dt / (target > energy ? 0.022 : 0.065)))
        fraction += dt / 0.026
        let steps = min(samples.count, Int(fraction))
        fraction -= floor(fraction)
        if steps > 0 {
            samples.removeFirst(steps)
            samples.append(contentsOf: repeatElement(energy, count: steps))
        }
    }

    func amplitude(at index: Int) -> CGFloat {
        let next = index == Self.count - 1 ? energy : samples[index + 1]
        return samples[index] * (1 - fraction) + next * fraction
    }
}

final class HUDView: NSView {
    var wave = VoiceWave()
    var reduceMotion = false
    /// Timestamp of the latest frame, used to drive the ambient island effects.
    private var time: TimeInterval = 0
    var transcribing = false {
        didSet {
            guard oldValue != transcribing else { return }
            refreshPreview()
        }
    }
    var layout: HUDLayout? {
        didSet {
            if layout?.textRect != oldValue?.textRect { rebuildText() }
            needsDisplay = true
        }
    }

    private var committedText = ""
    private var pendingText = ""
    private var textSeparator = " "
    private var renderedText: NSAttributedString?
    /// Prompt shown when there is no transcript yet ("Speak…", "Transcribing…").
    var placeholder: String? {
        didSet {
            guard placeholder != oldValue else { return }
            rebuildText()
            needsDisplay = true
        }
    }

    // The middle responds first. Short, unequal delays on either side
    // let each syllable travel outwards without a synthetic oscillation.
    private let delays = [5, 3, 1, 0, 2, 4, 6]
    private let peaks: [CGFloat] = [7, 12, 16, 20, 14, 17, 8]
    private let colors = (0..<VoiceWave.count).map { i in
        NSColor(srgbRed: 1, green: 0.39 + CGFloat(i) * 0.069, blue: 0.22, alpha: 1)
    }

    override var isOpaque: Bool { false }

    func setPreview(committed: String, pending: String, separator: String = " ") {
        guard committed != committedText || pending != pendingText || separator != textSeparator else { return }
        committedText = committed
        pendingText = pending
        textSeparator = separator
        rebuildText()
        needsDisplay = true
    }

    func refreshPreview() {
        rebuildText()
        needsDisplay = true
    }

    func advance(transcribing: Bool, level: CGFloat) {
        self.transcribing = transcribing
        let now = ProcessInfo.processInfo.systemUptime
        time = now
        wave.advance(to: now, transcribing: transcribing, level: level)
        needsDisplay = true
    }

    // MARK: - Live transcript

    private static let textFont: NSFont = {
        let base = NSFont.systemFont(ofSize: HUDLayout.textFontSize, weight: .medium)
        if let rounded = base.fontDescriptor.withDesign(.rounded) {
            return NSFont(descriptor: rounded, size: HUDLayout.textFontSize) ?? base
        }
        return base
    }()

    /// Fits the newest words into `layout.textRect`: older words scroll off the top,
    /// the newest line is always kept, and in-flight words are dimmed.
    private func rebuildText() {
        guard let layout, let textRect = layout.textRect else {
            renderedText = nil
            return
        }
        struct Token {
            let text: String
            let pending: Bool
        }
        let maxCommitted = 120
        let maxPending = 40
        var tokens: [Token] = committedText.split(whereSeparator: \.isWhitespace).suffix(maxCommitted).map {
            Token(text: String($0), pending: false)
        }
        if HUDSettings.shared.pendingWordsDimmed {
            tokens += pendingText.split(whereSeparator: \.isWhitespace).suffix(maxPending).map {
                Token(text: String($0), pending: true)
            }
        }
        let committedColor = NSColor(white: 0.97, alpha: transcribing ? 0.6 : 1)
        let pendingColor = NSColor(white: 0.97, alpha: transcribing ? 0.3 : 0.45)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.alignment = .left
        let font = Self.textFont

        if let placeholder, !placeholder.isEmpty, transcribing || tokens.isEmpty {
            renderedText = NSAttributedString(string: placeholder, attributes: [
                .font: font,
                .paragraphStyle: paragraph,
                .foregroundColor: NSColor(white: 0.97, alpha: transcribing ? 0.55 : 0.7),
            ])
            return
        }
        guard !tokens.isEmpty else {
            renderedText = nil
            return
        }

        func attributed(_ slice: ArraySlice<Token>) -> NSAttributedString {
            let out = NSMutableAttributedString()
            for (offset, token) in slice.enumerated() {
                if offset > 0 && !textSeparator.isEmpty {
                    out.append(NSAttributedString(string: textSeparator, attributes: [.font: font, .paragraphStyle: paragraph]))
                }
                out.append(NSAttributedString(string: token.text, attributes: [
                    .font: font,
                    .paragraphStyle: paragraph,
                    .foregroundColor: token.pending ? pendingColor : committedColor,
                ]))
            }
            return out
        }

        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let maxSize = CGSize(width: textRect.width, height: .greatestFiniteMagnitude)
        // Grow the visible tail one word at a time from the newest word back
        // until the block no longer fits the text area.
        var best: NSAttributedString?
        var start = tokens.count
        while start > 0 {
            start -= 1
            let candidate = attributed(tokens[start...])
            let height = candidate.boundingRect(with: maxSize, options: options).height
            if height <= textRect.height + 0.5 {
                best = candidate
            } else {
                break
            }
        }
        renderedText = best ?? attributed(tokens.suffix(1))
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let layout else { return }
        if layout.placement == .notchIsland {
            drawIsland(layout)
            return
        }
        NSColor.black.setFill()
        switch layout.placement {
        case .capsule:
            let radius = layout.textRect == nil ? bounds.height / 2 : layout.cornerRadius
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        case .notchSide:
            // Continue the flat bottom edge and round only the new outer corner.
            var rect = bounds
            rect.origin.x -= 14
            rect.size.width += 14
            rect.size.height += 12
            NSBezierPath(roundedRect: rect, xRadius: layout.cornerRadius, yRadius: layout.cornerRadius).fill()
        case .notchIsland:
            break
        }

        drawWave(layout)

        if let textRect = layout.textRect, let text = renderedText {
            text.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        }
    }

    /// Notch Island: one continuous opaque black shape, flush with the top edge
    /// and flaring outward through concave shoulders into a rounded-bottom body.
    /// The body stretches outward and downward as `islandProgress` goes from 0
    /// to 1, while the waveform stays anchored just below the notch and the
    /// transcript fades in near the end.
    private func drawIsland(_ layout: HUDLayout) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let shape = islandShapePath(layout)
        context.saveGState()
        context.addPath(shape)
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        context.fillPath()
        // Clip the effects, waveform and transcript to the black shape so nothing
        // draws onto the transparent canvas while the panel is morphing.
        context.addPath(shape)
        context.clip()
        drawLiquidSheen(layout)   // subtle slow highlight across the panel
        drawUnderGlow(layout)     // voice-reactive amber glow behind the waveform
        if !reduceMotion { drawWaveRibbon(layout) }
        drawWave(layout)
        if let textRect = layout.textRect, let text = renderedText, layout.textAlpha > 0.001 {
            context.saveGState()
            context.setAlpha(layout.textAlpha)
            let rect = textRect.offsetBy(dx: 0, dy: layout.textOffsetY)
            text.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
            context.restoreGState()
        }
        context.restoreGState()
    }

    private func islandShapePath(_ layout: HUDLayout) -> CGPath {
        let body = layout.islandBody ?? bounds.size
        let width = bounds.width
        let height = bounds.height
        let minX = (width - body.width) / 2
        let maxX = minX + body.width
        let bottomY = (height - layout.notchHeight) - body.height
        let topY = height
        let shapeHeight = max(0, topY - bottomY)
        let br = min(layout.cornerRadius, body.width / 2, shapeHeight / 2)
        // Outward-curving shoulders: the panel flares wider than its body sides
        // as it meets the top edge, so the corners curve outside, not inside.
        let flare = min(layout.shoulderFlare, (width - body.width) / 2,
                        max(0, shapeHeight - br))
        let path = CGMutablePath()
        func corner(tangent1: CGPoint, tangent2: CGPoint, radius: CGFloat) {
            if radius > 0.01 {
                path.addArc(tangent1End: tangent1, tangent2End: tangent2, radius: radius)
            } else {
                path.addLine(to: tangent1)
            }
        }
        path.move(to: CGPoint(x: minX + br, y: bottomY))
        path.addLine(to: CGPoint(x: maxX - br, y: bottomY))
        // Rounded bottom-right outer corner.
        corner(tangent1: CGPoint(x: maxX, y: bottomY),
               tangent2: CGPoint(x: maxX, y: bottomY + br), radius: br)
        // Right side up to the outward shoulder.
        path.addLine(to: CGPoint(x: maxX, y: topY - flare))
        corner(tangent1: CGPoint(x: maxX, y: topY),
               tangent2: CGPoint(x: maxX + flare, y: topY), radius: flare)
        // Full-width top edge flush with the screen top.
        path.addLine(to: CGPoint(x: minX - flare, y: topY))
        corner(tangent1: CGPoint(x: minX, y: topY),
               tangent2: CGPoint(x: minX, y: topY - flare), radius: flare)
        // Left side down to the rounded bottom-left corner.
        path.addLine(to: CGPoint(x: minX, y: bottomY + br))
        corner(tangent1: CGPoint(x: minX, y: bottomY),
               tangent2: CGPoint(x: minX + br, y: bottomY), radius: br)
        path.closeSubpath()
        return path
    }

    /// A very dark, slow highlight sliding diagonally across the panel, like a
    /// liquid sheen on black glass. Kept subtle so the panel stays essentially black.
    private func drawLiquidSheen(_ layout: HUDLayout) {
        guard !reduceMotion, let context = NSGraphicsContext.current?.cgContext else { return }
        let width = bounds.width
        let height = bounds.height
        let phase = CGFloat((time.truncatingRemainder(dividingBy: 5.5)) / 5.5)
        let centerX = -0.35 * width + phase * 1.7 * width
        let band = width * 0.34
        let slant = height * 0.6
        let colors = [
            CGColor(srgbRed: 1, green: 0.92, blue: 0.82, alpha: 0),
            CGColor(srgbRed: 1, green: 0.92, blue: 0.82, alpha: 0.055),
            CGColor(srgbRed: 1, green: 0.92, blue: 0.82, alpha: 0),
        ]
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                        colors: colors as CFArray, locations: [0, 0.5, 1]) else { return }
        let start = CGPoint(x: centerX - band / 2 - slant / 2, y: height + slant / 2)
        let end = CGPoint(x: centerX + band / 2 + slant / 2, y: -slant / 2)
        context.drawLinearGradient(gradient, start: start, end: end,
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    /// Soft amber glow behind the waveform that breathes with the microphone
    /// level (or pulses while transcribing). It stays visible at rest so the
    /// island never looks dead while the "Speak…" prompt is showing.
    private func drawUnderGlow(_ layout: HUDLayout) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let energy = min(1, max(0, reduceMotion ? max(wave.energy, transcribing ? 0.35 : 0) : wave.energy))
        let pulse: CGFloat = reduceMotion ? 0.75 : 0.82 + 0.18 * sin(time * 3.2)
        let level: CGFloat = transcribing
            ? 0.55 + 0.25 * pulse
            : 0.22 + 0.78 * energy
        let alpha = 0.08 + 0.20 * level * (transcribing ? pulse : 1)
        let rx: CGFloat = 100 + 24 * energy
        let ry: CGFloat = 14 + 4 * energy
        let center = CGPoint(x: layout.dotsCenter.x, y: layout.dotsCenter.y - 2)
        let colors = [
            CGColor(srgbRed: 1, green: 0.45, blue: 0.14, alpha: alpha),
            CGColor(srgbRed: 1, green: 0.36, blue: 0.10, alpha: alpha * 0.45),
            CGColor(srgbRed: 1, green: 0.30, blue: 0.08, alpha: 0),
        ]
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                        colors: colors as CFArray, locations: [0, 0.45, 1]) else { return }
        context.saveGState()
        context.translateBy(x: center.x, y: center.y)
        context.scaleBy(x: 1, y: ry / rx)
        context.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0,
                                   endCenter: .zero, endRadius: rx, options: [])
        context.restoreGState()
    }

    /// A thin flowing amber ribbon behind the dotted waveform. It widens and
    /// ripples with voice energy and stays softly visible at rest.
    private func drawWaveRibbon(_ layout: HUDLayout) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let center = layout.dotsCenter
        let energy = min(1, max(0, wave.energy))
        let pulse: CGFloat = transcribing ? 0.55 + 0.25 * sin(time * 4.0) : 0
        let amplitude = max(energy, pulse)
        let halfWidth: CGFloat = 32 + 52 * amplitude
        let steps = 28
        let path = CGMutablePath()
        for i in 0...steps {
            let u = CGFloat(i) / CGFloat(steps) * 2 - 1
            let x = center.x + u * halfWidth
            let envelope = 1 - u * u
            let ripple = sin(time * 7.0 + u * 5.2) * 0.55
                + sin(time * 4.1 - u * 3.0) * 0.45
            let y = center.y + ripple * (0.5 + 2.4 * amplitude) * envelope
            if i == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        context.saveGState()
        context.setShadow(offset: .zero, blur: 6,
                          color: CGColor(srgbRed: 1, green: 0.38, blue: 0.10, alpha: 0.5))
        context.setStrokeColor(CGColor(srgbRed: 1, green: 0.52, blue: 0.20,
                                       alpha: 0.30 + 0.34 * amplitude))
        context.setLineWidth(1.6 + 1.2 * amplitude)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.addPath(path)
        context.strokePath()
        context.restoreGState()
    }

    private func drawWave(_ layout: HUDLayout) {
        let center = layout.dotsCenter
        let t = min(1, wave.processing / 0.16)
        let blend = reduceMotion && wave.processing > 0 ? 1 : t * t * (3 - 2 * t)
        for i in 0..<VoiceWave.count {
            let offset = CGFloat(i - 3)
            let isDot = i % 2 == 1
            if blend == 1 && !isDot { continue }
            let amplitude = reduceMotion ? wave.energy : wave.amplitude(at: VoiceWave.count - 1 - delays[i])
            let pulse = reduceMotion ? 1 : 0.5 + 0.5 * cos(wave.processing * 8 - offset * 0.85)
            let width: CGFloat = 3.2 + (isDot ? blend * (0.65 + 1.3 * pulse) : 0)
            let height = width + (1 - blend) * amplitude * (peaks[i] * 1.3 - width)
            let x = center.x + offset * 5.5
            let alpha = isDot ? 1 - blend * 0.6 * (1 - pulse) : 1 - blend
            colors[i].withAlphaComponent(alpha).setFill()
            drawColumn(x: x, width: width, extent: (height - width) / 2, midY: center.y,
                       color: colors[i], alpha: alpha)
        }
    }

    // Keep one steady dot per column. Grow the next pair continuously as
    // the original waveform crosses each row, without rounding the audio.
    private func drawColumn(x: CGFloat, width: CGFloat, extent: CGFloat, midY: CGFloat,
                            color: NSColor, alpha: CGFloat) {
        NSBezierPath(ovalIn: NSRect(x: x - width / 2, y: midY - width / 2, width: width, height: width)).fill()
        let pitch: CGFloat = 3.6
        for row in 1...3 {
            let amount = min(1, extent / pitch - CGFloat(row - 1))
            if amount <= 0 { break }
            let radius = 0.95 + 0.55 * amount
            let offset = CGFloat(row) * pitch
            color.withAlphaComponent(alpha * amount).setFill()
            for y in [midY - offset, midY + offset] {
                NSBezierPath(ovalIn: NSRect(x: x - radius, y: y - radius,
                                            width: 2 * radius, height: 2 * radius)).fill()
            }
        }
    }
}
