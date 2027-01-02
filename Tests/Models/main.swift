import Foundation

let suite = "TinyDictateModelTest." + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
defaults.set("hi", forKey: "lang")
let preferences = ModelPreferences(defaults: defaults)
precondition(preferences.active == .tiny)
preferences.selectApple("en")
precondition(defaults.string(forKey: "lang") == "hi")
precondition(ModelPreferences(defaults: defaults).appleLanguage == "en")
let audio = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let samples = audio.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
let tiny = await SpeechModel.tiny.recognize(samples, language: "en", terms: []) { "tiny" }
precondition(tiny.used == .tiny && tiny.text == "tiny")
if #available(macOS 26, *) {
    precondition(ModelPreferences(defaults: defaults).active == .apple)
    let catalog = await AppleSpeech.languages()
    print("Apple languages", catalog.installed.count, "installed,", catalog.supported.count, "supported")
    if await AppleSpeech.installed("en") != nil { precondition(catalog.installed.contains("en")) }
    defaults.removeObject(forKey: "activeSpeechModel")
    defaults.removeObject(forKey: "appleSpeechLanguage")
    defaults.set("en", forKey: "lang")
    defaults.set("Apple Speech", forKey: "speechModel.en")
    let migrated = ModelPreferences(defaults: defaults)
    precondition(migrated.active == .apple && migrated.appleLanguage == "en")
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
preferences.selectTiny()
precondition(ModelPreferences(defaults: defaults).active == .tiny)
precondition(preferences.appleLanguage == "en")
print("Model selection tests passed")
