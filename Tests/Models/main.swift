import Foundation

let suite = "TinyDictateModelTest." + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
precondition(SpeechModel.selected(for: "en", defaults: defaults) == .tiny)
SpeechModel.apple.save(for: "en", defaults: defaults)
precondition(SpeechModel.selected(for: "uk", defaults: defaults) == .tiny)
let audio = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let samples = audio.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
let tiny = await SpeechModel.tiny.recognize(samples, language: "en", terms: []) { "tiny" }
precondition(tiny.used == .tiny && tiny.text == "tiny")
if #available(macOS 26, *) {
    precondition(SpeechModel.selected(for: "en", defaults: defaults) == .apple)
    let unavailable = await SpeechModel.apple.recognize(samples, language: "zz", terms: []) { "fallback" }
    precondition(unavailable.used == .tiny && unavailable.text == "fallback")
    if let locale = await AppleSpeech.installed("en") {
        print("Testing Apple Speech", locale.identifier)
        for terms in [[], ["TinyDictate", "ASR"]] {
            let result = await SpeechModel.apple.recognize(samples, language: "en", terms: terms) { "unexpected fallback" }
            print(result.used.rawValue, result.text)
            precondition(result.used == .apple && result.text.lowercased().contains("test"))
        }
    } else { print("Skipped live Apple test because no English asset is installed") }
}
SpeechModel.tiny.save(for: "en", defaults: defaults)
precondition(SpeechModel.selected(for: "en", defaults: defaults) == .tiny)

// Hinglish (`hi-Latn`) always uses TinyASR, even with a stale Apple preference.
SpeechModel.apple.save(for: "hi-Latn", defaults: defaults)
precondition(SpeechModel.selected(for: "hi-Latn", defaults: defaults) == .tiny)
let hinglish = await SpeechModel.apple.recognize(samples, language: "hi-Latn", terms: []) { "hinglish" }
precondition(hinglish.used == .tiny && hinglish.text == "hinglish")
precondition(Languages.modelCode(for: "hi-Latn") == "hi")
precondition(Languages.modelCode(for: "en") == "en")
precondition(Languages.displayLanguages(from: ["en", "ru", "uk", "hi", "mr", "ur"]) == ["en", "ru", "uk", "hi", "hi-Latn", "mr", "ur"])
precondition(Languages.displayLanguages(from: ["en", "ru", "uk"]) == ["en", "ru", "uk"])
precondition(Languages.resolvedInitialLanguage(saved: "hi-Latn", available: ["en", "hi", "hi-Latn"]) == "hi-Latn")
precondition(Languages.resolvedInitialLanguage(saved: "bogus", available: ["en", "hi", "hi-Latn"]) == "en")
precondition(Languages.resolvedInitialLanguage(saved: nil, available: ["hi", "hi-Latn"]) == "hi")
print("Model selection tests passed")
