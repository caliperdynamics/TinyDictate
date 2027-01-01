import AppKit
import QuartzCore

/// A read-only overlay. Coordinates from Accessibility start at the top of the primary display.
final class TranscriptPreview: NSPanel {
    private let label = NSTextField(wrappingLabelWithString: "")
    private let viewport = NSView()
    private let anchor: NSRect
    private let card = NSView()
    private let pillView = NSView()
    private let cardOutline = CALayer()
    private let pillOutline = CALayer()
    private let bars = (0..<3).map { _ in CALayer() }
    private let analyzer = SpectrumAnalyzer()
    private var wave = VoiceWave()
    private let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    private static let pillSize = CGSize(width: 36, height: 18)
    private static let pillOverlap = pillSize.height / 2
    private static let textInset: CGFloat = 12
    private static let shadowMargin: CGFloat = 30
    private var hasText = false
    private var processing = false

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(caret: NSRect?) {
        anchor = caret ?? NSRect(origin: NSEvent.mouseLocation, size: .zero)
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none

        // Leave transparent space for the shadow without moving the caption away from the caret.
        let container = NSView()
        container.wantsLayer = true
        contentView = container
        container.addSubview(card)
        card.wantsLayer = true
        let layer = card.layer!
        layer.cornerRadius = 12
        layer.masksToBounds = false
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let ink = dark ? NSColor(srgbRed: 12/255, green: 13/255, blue: 16/255, alpha: 1)
                       : NSColor(srgbRed: 26/255, green: 27/255, blue: 31/255, alpha: 1)
        layer.backgroundColor = ink.cgColor
        // A close shadow defines the edge while the wider one lifts the panel over text.
        if let edge = container.layer {
            edge.shadowColor = NSColor.black.cgColor
            edge.shadowOffset = CGSize(width: 0, height: -1)
            edge.shadowRadius = 2.5
            edge.shadowOpacity = dark ? 0.65 : 0.32
        }
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = dark ? 0.76 : 0.42
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: -5)
        // AppKit reorders backing layers. Keep both surfaces in the same view hierarchy.
        container.addSubview(pillView, positioned: .above, relativeTo: card)
        pillView.layer = CALayer()
        pillView.clipsToBounds = false
        pillView.wantsLayer = true
        let pill = pillView.layer!
        pill.name = "Voice pill"
        pill.masksToBounds = false
        pill.backgroundColor = layer.backgroundColor
        pill.cornerRadius = Self.pillOverlap
        pill.shadowOpacity = 0.2
        pill.shadowRadius = 2
        pill.shadowOffset = CGSize(width: 0, height: -1)
        for (surface, outline) in [(layer, cardOutline), (pill, pillOutline)] {
            surface.borderColor = NSColor.white.withAlphaComponent(0.50).cgColor
            outline.name = "Outer border"
            outline.borderColor = NSColor.black.withAlphaComponent(0.45).cgColor
            surface.addSublayer(outline)
        }
        let colors = [(121, 68), (147, 81), (179, 101)]
        for (index, bar) in bars.enumerated() {
            let (green, blue) = colors[index]
            bar.backgroundColor = NSColor(srgbRed: 1, green: CGFloat(green)/255,
                                           blue: CGFloat(blue)/255, alpha: 1).cgColor
            bar.cornerRadius = 0.5
            bar.bounds.size = CGSize(width: 1, height: 2)
            pill.addSublayer(bar)
        }
        label.font = .systemFont(ofSize: 16)
        viewport.clipsToBounds = true
        card.addSubview(viewport)
        viewport.addSubview(label)
    }

    // Each stroke occupies one physical pixel on its own side of the surface edge.
    private func layoutBorder(_ outline: CALayer, scale: CGFloat) {
        guard let surface = outline.superlayer else { return }
        let pixel = 1 / scale
        surface.borderWidth = pixel
        outline.contentsScale = scale
        outline.borderWidth = pixel
        outline.cornerRadius = surface.cornerRadius + pixel
        outline.frame = surface.bounds.insetBy(dx: -pixel, dy: -pixel)
    }

    static func frame(for anchor: NSRect, size: NSSize, in screen: NSRect) -> NSRect {
        let x = min(max(anchor.minX - textInset, screen.minX), screen.maxX - size.width)
        let above = anchor.maxY + 10
        // Measure the gap from the outer edge of the pill when the caption sits below the caret.
        let y = above + size.height + pillOverlap <= screen.maxY ? above : anchor.minY - 10 - pillOverlap - size.height
        return NSRect(x: x, y: max(screen.minY, min(y, screen.maxY - size.height - pillOverlap)),
                      width: size.width, height: size.height)
    }

    func beginProcessing() {
        processing = true
        if isVisible && !hasText { show("") }
    }

    func updateWaveform(samples: [Float] = [], now: TimeInterval = CACurrentMediaTime()) {
        let spectrum = processing ? VoiceSpectrum.silent : analyzer.analyze(samples)
        wave.advance(to: now, transcribing: processing, spectrum: spectrum.volume < 0.2 ? .silent : spectrum)
        let levels = (0..<VoiceWave.count).map { wave.displayAmplitude(column: $0, reduceMotion: reduceMotion) }
        // Group neighboring bands for speech. Use adjacent columns for the processing ripple.
        let amplitudes = processing ? [levels[2], levels[3], levels[4]]
            : [max(levels[0], levels[1]), max(levels[2], levels[3], levels[4]), max(levels[5], levels[6])]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, bar) in bars.enumerated() {
            let amplitude = amplitudes[index]
            bar.bounds.size.height = 2 + (amplitude < 0.02 ? 0 : amplitude * (index == 1 ? 12 : 8))
        }
        CATransaction.commit()
    }

    // Styling stays in the panel. Only the original plain transcript reaches the paste path.
    private func caption(_ text: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 5
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 16),
            .paragraphStyle: paragraph,
            .foregroundColor: NSColor(white: text.isEmpty ? 0.78 : 0.96, alpha: 1)
        ]
        let value = text.isEmpty ? (processing ? "Finishing…" : "Listening…") : String(text.suffix(600))
        return NSAttributedString(string: value, attributes: attributes)
    }

    func show(_ text: String) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(anchor.origin) }) ?? NSScreen.main
        else { orderOut(nil); return }
        hasText = !text.isEmpty
        let area = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        label.attributedStringValue = caption(text)
        let natural = label.sizeThatFits(NSSize(width: 10000, height: 10000))
        let padding = 2 * Self.textInset
        let width = min(428 - padding, area.width - padding, max(Self.pillSize.width, ceil(natural.width) + 2))
        let height = ceil(label.sizeThatFits(NSSize(width: width, height: 30000)).height)
        let visibleHeight = min(height, 6 * 24 - 5)
        let topInset = Self.pillOverlap + 9
        let bottomInset: CGFloat = 11
        let size = NSSize(width: width + padding, height: visibleHeight + topInset + bottomInset)
        let frame = Self.frame(for: anchor, size: size, in: area)
        let margin = Self.shadowMargin
        setFrame(frame.insetBy(dx: -margin, dy: -margin), display: false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        card.frame = NSRect(origin: NSPoint(x: margin, y: margin), size: size)
        if let layer = card.layer {
            let origin = CGPoint(x: card.frame.minX + 12, y: card.frame.maxY - Self.pillOverlap)
            pillView.frame = CGRect(origin: origin, size: Self.pillSize)
            // Snap both vertical edges to pixels while allowing smooth changes in height.
            let scale = screen.backingScaleFactor
            layoutBorder(cardOutline, scale: scale)
            layoutBorder(pillOutline, scale: scale)
            let pitch: CGFloat = 5
            for (index, bar) in bars.enumerated() {
                bar.contentsScale = scale
                let left = pillView.bounds.midX - bar.bounds.width / 2
                let x = (left * scale).rounded() / scale + CGFloat(index - 1) * pitch
                bar.position = CGPoint(x: x + bar.bounds.width / 2, y: pillView.bounds.midY)
            }
            contentView?.layer?.shadowPath = CGPath(roundedRect: card.frame, cornerWidth: layer.cornerRadius,
                                                    cornerHeight: layer.cornerRadius, transform: nil)
            layer.shadowPath = CGPath(roundedRect: card.bounds, cornerWidth: layer.cornerRadius,
                                      cornerHeight: layer.cornerRadius, transform: nil)
        }
        // Keep the newest lines in view, even when earlier sentences are revised.
        viewport.frame = NSRect(x: Self.textInset, y: bottomInset, width: width, height: visibleHeight)
        label.frame = NSRect(x: 0, y: 0, width: width, height: height)
        CATransaction.commit()
        if !isVisible { orderFrontRegardless() }
    }
}
