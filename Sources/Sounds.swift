import AppKit
import AVFoundation

/// Short dictation cues. Menu previews and recording share the same players.
final class Sounds: NSObject, NSMenuDelegate {
    enum Pair: String, CaseIterable {
        case classic, arcade

        var prefix: String { self == .classic ? "" : rawValue + "-" }
    }

    enum Cue: String, CaseIterable {
        case start, stop, cancel, error

        func resource(for pair: Pair) -> String {
            switch self {
            case .start, .stop: return pair.prefix + rawValue
            case .cancel, .error: return rawValue
            }
        }
    }

    private let defaults: UserDefaults
    private static let key = "dictationSounds"
    private var selected: Pair
    private var players: [String: AVAudioPlayer] = [:]
    private var current: AVAudioPlayer?
    private let pointerLocation: () -> NSPoint
    private var trackingTimer: Timer?
    private var hovered: Pair?
    private var previewing: (pair: Pair, start: TimeInterval, released: Bool)?
    private var rows: [Pair: SoundMenuRow] = [:]
    private let releaseDelay: TimeInterval = 0.9
    var currentResource: String? { current?.url?.deletingPathExtension().lastPathComponent }
    let menu = NSMenu(title: "Dictation Sounds")

    init(defaults: UserDefaults = .standard, bundle: Bundle = .main,
         pointerLocation: @escaping () -> NSPoint = { NSEvent.mouseLocation }) {
        self.pointerLocation = pointerLocation
        self.defaults = defaults
        selected = Pair(rawValue: defaults.string(forKey: Self.key) ?? "") ?? .classic
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        for pair in Pair.allCases {
            let item = menu.addItem(withTitle: pair.rawValue.capitalized, action: #selector(selectPair(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = pair.rawValue
            item.state = pair == selected ? .on : .off
            let row = SoundMenuRow(item: item, preview: { [weak self] in
                self?.preview(pair)
            })
            rows[pair] = row
            item.view = row
            for cue in Cue.allCases {
                let name = cue.resource(for: pair)
                guard players[name] == nil else { continue }
                guard let url = bundle.url(forResource: name, withExtension: "wav", subdirectory: "sounds"),
                      let player = try? AVAudioPlayer(contentsOf: url) else {
                    Log.write("sound \(name) missing")
                    continue
                }
                player.volume = 0.7
                player.prepareToPlay()
                players[name] = player
            }
        }
    }

    @objc private func selectPair(_ sender: NSMenuItem) {
        guard sender.isEnabled, let name = sender.representedObject as? String, let pair = Pair(rawValue: name) else { return }
        selected = pair
        defaults.set(name, forKey: Self.key)
        for item in menu.items {
            item.state = item === sender ? .on : .off
            (item.view as? SoundMenuRow)?.update(item)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        // AppKit runs its own tracking loop for menus. Sample only while this
        // submenu is visible, including when moving between a label and its button.
        trackingTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            self?.trackPreview()
        }
        trackingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func menuDidClose(_ menu: NSMenu) {
        trackingTimer?.invalidate()
        trackingTimer = nil
        hovered = nil
        if previewing != nil { stopPlayback() }
    }

    private func trackPreview() {
        let point = pointerLocation()
        let pair = rows.first { $0.value.containsPointer(point) }?.key
        if pair != hovered {
            hovered = pair
            if let pair { preview(pair) }
            else if previewing != nil { stopPlayback() }
        }
        guard let active = previewing else { return }
        let elapsed = CACurrentMediaTime() - active.start
        if elapsed >= releaseDelay && !active.released {
            playCue(.stop, for: active.pair)
            previewing?.released = true
        }
        let duration = releaseDelay + (players[Cue.stop.resource(for: active.pair)]?.duration ?? 0)
        if elapsed >= duration && current?.isPlaying != true {
            stopPlayback()
        } else {
            rows[active.pair]?.progress = min(elapsed / duration, 1)
        }
    }

    private func preview(_ pair: Pair) {
        stopPlayback()
        previewing = (pair, CACurrentMediaTime(), false)
        playCue(.start, for: pair)
    }

    func setDictating(_ active: Bool) {
        if active && menu.items.first?.isEnabled == true { stopPlayback() }
        for item in menu.items {
            item.isEnabled = !active
            (item.view as? SoundMenuRow)?.update(item)
        }
    }

    private func stopPlayback() {
        if let active = previewing { rows[active.pair]?.progress = 0 }
        previewing = nil
        current?.stop()
        current = nil
    }

    func play(_ cue: Cue) {
        stopPlayback()
        playCue(cue, for: selected)
    }

    private func playCue(_ cue: Cue, for pair: Pair) {
        current?.stop()
        guard let player = players[cue.resource(for: pair)] ?? players[cue.rawValue] else { return }
        current = player
        player.currentTime = 0
        player.play()
    }
}

/// Keep the menu open for comparisons. Only the name commits a selection.
private final class SoundMenuRow: NSView {
    private let name = NSButton()
    private let listen = PreviewButton()
    var progress: Double {
        get { listen.progress }
        set { listen.progress = newValue }
    }

    func containsPointer(_ point: NSPoint) -> Bool {
        guard listen.isEnabled, let window, window.isVisible else { return false }
        return bounds.contains(convert(window.convertPoint(fromScreen: point), from: nil))
    }
    private let preview: () -> Void

    init(item: NSMenuItem, preview: @escaping () -> Void) {
        self.preview = preview
        super.init(frame: NSRect(x: 0, y: 0, width: 176, height: 30))
        autoresizingMask = [.width]
        name.frame = NSRect(x: 8, y: 0, width: 126, height: 30)
        name.autoresizingMask = [.width]
        name.title = item.title
        name.font = .menuFont(ofSize: 0)
        name.alignment = .left
        name.imagePosition = .imageLeading
        name.image = NSImage(size: NSSize(width: 16, height: 16))
        name.alternateImage = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
        name.setButtonType(.toggle)
        name.action = #selector(choose)
        listen.frame = NSRect(x: 136, y: 1, width: 30, height: 28)
        listen.autoresizingMask = [.minXMargin]
        listen.title = ""
        listen.image = NSImage(systemSymbolName: "play.circle.fill", accessibilityDescription: nil)
        listen.imagePosition = .imageOnly
        listen.symbolConfiguration = .init(pointSize: 14, weight: .regular)
        listen.contentTintColor = .systemBlue
        listen.toolTip = "Preview \(item.title) start and stop sounds"
        listen.setAccessibilityLabel("Preview \(item.title)")
        listen.action = #selector(playPreview)
        for button in [name, listen] {
            button.target = self
            button.isBordered = false
            addSubview(button)
        }
        update(item)
    }

    required init?(coder: NSCoder) { nil }

    func update(_ item: NSMenuItem) {
        name.state = item.state
        name.isEnabled = item.isEnabled
        listen.isEnabled = item.isEnabled
    }

    @objc private func playPreview() {
        guard enclosingMenuItem?.isEnabled == true else { return }
        preview()
    }

    @objc private func choose() {
        guard let item = enclosingMenuItem, item.isEnabled, let menu = item.menu else { return }
        menu.cancelTracking()
        menu.performActionForItem(at: menu.index(of: item))
    }
}

private final class PreviewButton: NSButton {
    var progress: Double = 0 {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard progress > 0 else { return }
        let ring = NSBezierPath()
        let start: CGFloat = isFlipped ? -90 : 90
        ring.appendArc(withCenter: NSPoint(x: bounds.midX, y: bounds.midY), radius: 11,
                       startAngle: start, endAngle: start + (isFlipped ? 360 : -360) * progress,
                       clockwise: !isFlipped)
        ring.lineWidth = 1.8
        ring.lineCapStyle = .round
        NSColor.systemBlue.setStroke()
        ring.stroke()
    }
}
