import AppKit
import AVFoundation

/// Short dictation cues. Menu previews and recording share the same players.
final class Sounds: NSObject {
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
    private var previewTimer: Timer?
    var currentResource: String? { current?.url?.deletingPathExtension().lastPathComponent }
    let menu = NSMenu(title: "Dictation Sounds")

    init(defaults: UserDefaults = .standard, bundle: Bundle = .main) {
        self.defaults = defaults
        selected = Pair(rawValue: defaults.string(forKey: Self.key) ?? "") ?? .classic
        super.init()
        menu.autoenablesItems = false
        for pair in Pair.allCases {
            let item = menu.addItem(withTitle: pair.rawValue.capitalized, action: #selector(selectPair(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = pair.rawValue
            item.state = pair == selected ? .on : .off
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
        for item in menu.items { item.state = item === sender ? .on : .off }
        play(.start)
        let timer = Timer(timeInterval: 0.9, repeats: false) { [weak self] _ in self?.play(.stop) }
        previewTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func setDictating(_ active: Bool) {
        if active && menu.items.first?.isEnabled == true { stopPlayback() }
        for item in menu.items { item.isEnabled = !active }
    }

    private func stopPlayback() {
        previewTimer?.invalidate()
        previewTimer = nil
        current?.stop()
        current = nil
    }

    func play(_ cue: Cue) {
        stopPlayback()
        guard let player = players[cue.resource(for: selected)] ?? players[cue.rawValue] else { return }
        current = player
        player.currentTime = 0
        player.play()
    }
}
