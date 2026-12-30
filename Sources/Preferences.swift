import Foundation

/// How the recording indicator is drawn. Raw values persist in UserDefaults.
enum HUDChoice: String, CaseIterable {
    case auto
    case notchIsland
    case notchSide
    case capsule
    case hidden

    var title: String {
        switch self {
        case .auto: return "Auto"
        case .notchIsland: return "Notch Island"
        case .notchSide: return "Notch Side"
        case .capsule: return "Capsule"
        case .hidden: return "Hidden"
        }
    }

    /// Styles that need a camera notch; they fall back to Capsule elsewhere.
    var needsNotch: Bool {
        self == .notchIsland || self == .notchSide
    }
}

/// When live transcription runs and which pass produces the final text.
enum LiveTranscriptMode: String, CaseIterable {
    case off
    case hybrid
    case live

    var title: String {
        switch self {
        case .off: return "Off"
        case .hybrid: return "On — Best final"
        case .live: return "On — Live final"
        }
    }

    var toolTip: String {
        switch self {
        case .off: return "No text while speaking; transcribe once when you release Option."
        case .hybrid: return "Preview while you speak; the pasted text comes from the full-quality pass at release."
        case .live: return "With TinyASR, streaming text is pasted directly — fastest, may differ slightly from the full-quality pass. Apple Speech always uses its final pass."
        }
    }
}

/// UserDefaults-backed recording indicator and live transcript preferences.
final class HUDSettings {
    static let shared = HUDSettings()
    private let defaults = UserDefaults.standard

    var indicator: HUDChoice {
        get { HUDChoice(rawValue: defaults.string(forKey: Keys.indicator) ?? "") ?? .auto }
        set { defaults.set(newValue.rawValue, forKey: Keys.indicator) }
    }

    var liveTranscript: LiveTranscriptMode {
        get { LiveTranscriptMode(rawValue: defaults.string(forKey: Keys.liveMode) ?? "") ?? .hybrid }
        set { defaults.set(newValue.rawValue, forKey: Keys.liveMode) }
    }

    var liveLines: Int {
        get {
            let n = defaults.integer(forKey: Keys.liveLines)
            return n == 0 ? 2 : min(4, max(1, n))
        }
        set { defaults.set(min(4, max(1, newValue)), forKey: Keys.liveLines) }
    }

    var pendingWordsDimmed: Bool {
        get { defaults.object(forKey: Keys.pendingDimmed) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.pendingDimmed) }
    }

    private enum Keys {
        static let indicator = "hudStyle"
        static let liveMode = "liveTranscriptMode"
        static let liveLines = "liveTranscriptLines"
        static let pendingDimmed = "livePendingWordsDimmed"
    }
}
