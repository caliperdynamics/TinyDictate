import Foundation

func check(_ input: String, _ expected: String) {
    let actual = HinglishTransliteration.romanize(input)
    precondition(actual == expected, "romanize(\(input)) = \(actual), expected \(expected)")
    precondition(!actual.unicodeScalars.contains { (0x0900...0x097F).contains($0.value) },
                 "Devanagari scalar leaked for \(input): \(actual)")
}

// Natural-spelling lexicon (manual overrides + generated OpenHinglish / uccharan / LocalWhisper tables).
check("मैं आज ऑफिस जा रहा हूँ.", "main aaj office ja raha hoon.")
check("गिटहब पर पुश करो और पीआर खोलो.", "GitHub par push karo aur PR kholo.")
check("स्क्रीन पर temperature highlight करो और बताओ कि यह कहाँ है।",
      "screen par temperature highlight karo aur batao ki yah kahan hai.")
check("मैंने कहा कि भारत महान है", "maine kaha ki bharat mahan hai")
check("कृपया फ़ाइल सेव करें और फिर मुझे बताएं।", "kripya file save karein aur phir mujhe bataein.")
check("स्क्रीन पर 10% हाईलाइट करो", "screen par 10% highlight karo")

// Fallback rules: final schwa, nasal assimilation m before labials else n, Aam Hindi terminal vowels.
check("कंपन कंटक हवा नदी जादू बोलें कैसा दुनिया", "kampan kantak hava nadi jaadu bolein kaisa duniya")
check("नमस्ते दुनिया", "namaste duniya")
check("  मैं   ठीक हूँ।  ", "  main   theek hoon.  ")
check("।", ".")

// Pure-Latin input passes through byte-for-byte (canonical casing only in mixed-script input).
check("Hello, GitHub PR 123!", "Hello, GitHub PR 123!")
let english = "Highlight the temperature in the menu bar, it is twelve degrees."
precondition(HinglishTransliteration.romanize(english) == english)

// Language catalog: hi-Latn maps to the Hindi model and sits after Hindi in the menu.
precondition(Languages.modelCode(for: "hi-Latn") == "hi")
precondition(Languages.modelCode(for: "hi") == "hi")
precondition(Languages.modelCode(for: "en") == "en")
precondition(Languages.displayLanguages(from: ["en", "ru", "uk", "hi", "hi-Deva", "mr", "mr-Deva", "ur"])
              == ["en", "ru", "uk", "hi", "hi-Latn", "hi-Deva", "mr", "mr-Deva", "ur"])
precondition(Languages.displayLanguages(from: ["en", "ru", "uk"]) == ["en", "ru", "uk"])
precondition(Languages.menuTitle(for: "hi-Latn") == "Hinglish (Romanized Hindi)")
precondition(Languages.resolvedInitialLanguage(saved: "hi-Latn", available: ["en", "hi", "hi-Latn"]) == "hi-Latn")
precondition(Languages.resolvedInitialLanguage(saved: "bogus", available: ["hi", "hi-Latn", "en"]) == "en")
precondition(Languages.resolvedInitialLanguage(saved: nil, available: ["hi", "hi-Latn"]) == "hi")
precondition(Languages.resolvedInitialLanguage(saved: "hi-Deva", available: ["en", "hi", "hi-Latn", "hi-Deva"]) == "hi-Deva")

// Model-file resolution for --selftest.
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tinydictate-hinglish-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
for name in ["model.tzf", "model-hi-mr-ur.tzf"] {
    FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data())
}
for lang in ["en", "ru"] {
    precondition(Languages.modelFile(for: lang, in: dir).lastPathComponent == "model.tzf")
}
for lang in ["hi", "hi-Deva", "hi-Latn", "mr", "ur"] {
    precondition(Languages.modelFile(for: lang, in: dir).lastPathComponent == "model-hi-mr-ur.tzf")
}
precondition(Languages.selfTestModelLanguage(for: "hi-Latn") == "hi")
precondition(Languages.selfTestModelLanguage(for: "hi-Deva") == "hi")
precondition(Languages.selfTestModelLanguage(for: "en") == "en")

print("Hinglish transliteration and language catalog tests passed")
