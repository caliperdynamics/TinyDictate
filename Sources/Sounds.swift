import AVFoundation
import Foundation

/// Short dictation cue tones (start, stop, cancel, error).
final class Sounds {
    static let enabledKey = "soundEffectsEnabled"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
    }

    static var enabled: Bool {
        get { isEnabled() }
        set { setEnabled(newValue) }
    }

    private let defaults: UserDefaults
    private var players: [String: AVAudioPlayer] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        for name in ["start", "stop", "cancel", "error"] {
            guard let url = Bundle.main.url(forResource: name, withExtension: "wav", subdirectory: "sounds"),
                  let player = try? AVAudioPlayer(contentsOf: url)
            else {
                Log.write("sound \(name) missing")
                continue
            }
            player.volume = 0.7
            player.prepareToPlay()
            players[name] = player
        }
    }

    func play(_ name: String) {
        guard Self.isEnabled(defaults: defaults), let player = players[name] else { return }
        player.currentTime = 0
        player.play()
    }
}
