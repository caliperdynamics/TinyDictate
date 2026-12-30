import AppKit

/// Physical camera cutout on a built-in display. The cutout itself has no pixels;
/// content drawn "in the notch" is a black panel blended with the housing.
struct NotchMetrics {
    let minX: CGFloat
    let maxX: CGFloat
    /// Height of the notch cutout / menu bar strip at the top of the screen.
    let height: CGFloat
    /// Height of the menu-bar strip beside the notch (what the side tab hangs from).
    let menuBarHeight: CGFloat

    var width: CGFloat { maxX - minX }
    var centerX: CGFloat { (minX + maxX) / 2 }
}

enum HUDPlacement { case notchIsland, notchSide, capsule }

/// Resolved geometry for one HUD presentation. `frame` is in screen coordinates;
/// `dotsCenter`, `textRect` and `islandBody` are in view coordinates (origin bottom-left).
struct HUDLayout {
    let placement: HUDPlacement
    let frame: NSRect
    let notchHeight: CGFloat
    /// Bottom corner radius (island) or uniform corner radius (side tab / capsule).
    let cornerRadius: CGFloat
    /// Outward flare of the top edge above the body sides (Notch Island only).
    /// The concave shoulder arcs curve outward to meet the top edge, making the
    /// panel widest at the screen edge instead of rounding inward like a card.
    let shoulderFlare: CGFloat
    /// Dots/wave centre.
    let dotsCenter: CGPoint
    /// Region for the live transcript, if this layout shows one.
    let textRect: NSRect?
    /// Animated hanging body size (Notch Island only). The panel stays at the
    /// expanded canvas frame while the drawn shape interpolates inside it.
    let islandBody: CGSize?
    /// Notch Island animation progress: 0 = compact tab, 1 = expanded panel.
    let islandProgress: CGFloat
    /// Live-text reveal opacity and vertical slide (Notch Island only).
    let textAlpha: CGFloat
    let textOffsetY: CGFloat

    static let capsuleWaveStrip: CGFloat = 26
    static let textFontSize: CGFloat = 12
    static let textLineHeight: CGFloat = 16
    static let textTopGap: CGFloat = 5
    static let textBottomPadding: CGFloat = 10
    static let textSidePadding: CGFloat = 20
    static let waveStrip: CGFloat = 26
    static let islandExpandedWidth: CGFloat = 320
    static let islandCornerRadius: CGFloat = 24
    static let islandShoulderFlare: CGFloat = 14
    static let compactShoulderFlare: CGFloat = 10
    static let compactIslandRadius: CGFloat = 10
    static let capsuleWidth: CGFloat = 52
    static let capsuleHeight: CGFloat = 28
    static let capsuleExpandedWidth: CGFloat = 300
    static let sideWidth: CGFloat = 56

    /// The notch cutout on `screen`, or nil for displays without one.
    static func notchMetrics(for screen: NSScreen) -> NotchMetrics? {
        guard screen.safeAreaInsets.top >= 24,
              let left = screen.auxiliaryTopLeftArea,
              let right = screen.auxiliaryTopRightArea,
              right.minX > left.maxX, right.width >= 42 else { return nil }
        return NotchMetrics(minX: left.maxX, maxX: right.minX,
                            height: screen.safeAreaInsets.top, menuBarHeight: right.height)
    }

    /// Which presentation the user's choice resolves to on `screen` (nil = hidden).
    static func placement(for choice: HUDChoice, screen: NSScreen) -> HUDPlacement? {
        guard choice != .hidden else { return nil }
        let hasNotch = notchMetrics(for: screen) != nil
        switch choice {
        case .auto, .notchIsland: return hasNotch ? .notchIsland : .capsule
        case .notchSide: return hasNotch ? .notchSide : .capsule
        case .capsule: return .capsule
        case .hidden: return nil
        }
    }

    /// Resolves the user's HUD choice for `screen`. Returns nil when the HUD is hidden.
    /// `progress` is the Notch Island animation state (0 compact, 1 expanded).
    static func make(choice: HUDChoice, screen: NSScreen, liveText: Bool, lines: Int,
                     progress: CGFloat = 1) -> HUDLayout? {
        guard let placement = placement(for: choice, screen: screen) else { return nil }
        switch placement {
        case .notchIsland:
            guard let notch = notchMetrics(for: screen) else { return nil }
            return island(notch: notch, screen: screen, progress: progress,
                          lines: lines, showText: liveText)
        case .notchSide:
            guard let notch = notchMetrics(for: screen) else { return nil }
            return notchSide(notch, screen: screen)
        case .capsule:
            return capsule(screen: screen, liveText: liveText, lines: lines)
        }
    }

    private static func textHeight(_ lines: Int) -> CGFloat {
        CGFloat(min(4, max(1, lines))) * textLineHeight
    }

    private static func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }

    private static func smoothstep(_ t: CGFloat) -> CGFloat {
        let x = min(1, max(0, t))
        return x * x * (3 - 2 * x)
    }

    /// Geometry for the Notch Island at an animation progress from 0 (compact
    /// tab with just the waveform) to 1 (expanded panel with the transcript). The
    /// panel frame is always the expanded canvas so the window never resizes
    /// mid-animation; the black shape stretches outward and downward from the
    /// notch inside it, with the waveform anchored just below the notch.
    private static func island(notch: NotchMetrics, screen: NSScreen, progress: CGFloat,
                               lines: Int, showText: Bool) -> HUDLayout {
        let p = min(1, max(0, progress))
        let neckWidth = notch.width + 8
        let expandedWidth = max(islandExpandedWidth, neckWidth + 80)
        let expandedBodyWidth = max(neckWidth, expandedWidth - 2 * islandShoulderFlare)
        let textH = textHeight(lines)
        let expandedBody = waveStrip + textTopGap + textH + textBottomPadding
        let canvasHeight = notch.height + expandedBody
        let frame = NSRect(x: notch.centerX - expandedWidth / 2,
                           y: screen.frame.maxY - canvasHeight,
                           width: expandedWidth, height: canvasHeight)
        // The top edge flares outward past the body sides: the panel is widest
        // where it meets the screen top and eases into slightly narrower sides.
        let bodyWidth = lerp(neckWidth, expandedBodyWidth, p)
        let shoulderFlare = lerp(compactShoulderFlare, islandShoulderFlare, p)
        let bodyHeight = lerp(waveStrip, expandedBody, p)
        let shapeHeight = notch.height + bodyHeight
        let bottomRadius = min(lerp(compactIslandRadius, islandCornerRadius, p),
                               bodyWidth / 2, shapeHeight / 2)
        // Wave centre stays a fixed distance below the notch for every progress.
        let dots = CGPoint(x: expandedWidth / 2,
                           y: expandedBody - waveStrip / 2)
        // Wrap text at its final width throughout the animation so lines never reflow.
        let textWidth = max(0, expandedBodyWidth - 2 * textSidePadding)
        let hasTextRect = showText || p > 0.001
        let textRect: NSRect? = hasTextRect
            ? NSRect(x: islandShoulderFlare + textSidePadding, y: textBottomPadding,
                     width: textWidth, height: textH)
            : nil
        // Reveal the transcript only once the body has unfolded far enough to hold
        // it, fading and sliding up slightly during the last part of the expansion.
        let reveal = smoothstep((p - 0.78) / 0.22)
        return HUDLayout(placement: .notchIsland, frame: frame, notchHeight: notch.height,
                         cornerRadius: bottomRadius, shoulderFlare: shoulderFlare,
                         dotsCenter: dots, textRect: textRect,
                         islandBody: CGSize(width: bodyWidth, height: bodyHeight),
                         islandProgress: p, textAlpha: reveal, textOffsetY: -5 * (1 - reveal))
    }

    /// The original attached tab: a 70 pt black shape overlapping the notch housing's
    /// right corner (only the 42 pt right of the notch sit in the menu bar), dots
    /// 19 pt right of the notch edge.
    private static func notchSide(_ notch: NotchMetrics, screen: NSScreen) -> HUDLayout {
        let width = sideWidth
        let height = notch.menuBarHeight
        let frame = NSRect(x: notch.maxX - 14, y: screen.frame.maxY - height,
                           width: width, height: height)
        // Dots sit 19 pt right of the notch edge, vertically centred in the menu bar.
        let dots = CGPoint(x: width - 23, y: height / 2)
        return HUDLayout(placement: .notchSide, frame: frame, notchHeight: height,
                         cornerRadius: 12, shoulderFlare: 0, dotsCenter: dots, textRect: nil,
                         islandBody: nil, islandProgress: 1,
                         textAlpha: 1, textOffsetY: 0)
    }

    /// Floating capsule below the menu bar; the original 52x28 pill when no live
    /// transcript is shown, growing downward to fit up to `lines` lines of text.
    private static func capsule(screen: NSScreen, liveText: Bool, lines: Int) -> HUDLayout {
        let top = screen.visibleFrame.maxY - 4
        if !liveText {
            let frame = NSRect(x: screen.frame.midX - capsuleWidth / 2,
                               y: top - capsuleHeight,
                               width: capsuleWidth, height: capsuleHeight)
            return HUDLayout(placement: .capsule, frame: frame, notchHeight: 0,
                             cornerRadius: 14, shoulderFlare: 0,
                             dotsCenter: CGPoint(x: capsuleWidth / 2, y: capsuleHeight / 2),
                             textRect: nil, islandBody: nil, islandProgress: 1,
                             textAlpha: 1, textOffsetY: 0)
        }
        let textH = textHeight(lines)
        let height = capsuleWaveStrip + textTopGap + textH + textBottomPadding
        let width = capsuleExpandedWidth
        let frame = NSRect(x: screen.frame.midX - width / 2, y: top - height, width: width, height: height)
        // Dots strip at the top, transcript underneath.
        let dots = CGPoint(x: width / 2, y: height - capsuleWaveStrip / 2)
        let textRect = NSRect(x: textSidePadding, y: textBottomPadding,
                              width: width - 2 * textSidePadding, height: textH)
        return HUDLayout(placement: .capsule, frame: frame, notchHeight: 0,
                         cornerRadius: min(16, height / 2), shoulderFlare: 0,
                         dotsCenter: dots, textRect: textRect,
                         islandBody: nil, islandProgress: 1, textAlpha: 1, textOffsetY: 0)
    }
}
