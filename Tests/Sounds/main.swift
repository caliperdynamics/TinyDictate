import AppKit

let app = NSApplication.shared
let bundle = Bundle(url: URL(fileURLWithPath: CommandLine.arguments[1]))!
let suite = "TinyDictate.SoundTests." + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }

func makeSounds() -> Sounds { Sounds(defaults: defaults, bundle: bundle) }
func checked(_ sounds: Sounds) -> [String] {
    sounds.menu.items.filter { $0.state == .on }.map(\.title)
}
func waitForRelease() { RunLoop.main.run(until: Date().addingTimeInterval(1.1)) }

let resources = try FileManager.default.contentsOfDirectory(atPath: bundle.resourceURL!.appendingPathComponent("sounds").path)
precondition(Set(resources.filter { $0.hasSuffix(".wav") }) == [
    "start.wav", "stop.wav", "arcade-start.wav", "arcade-stop.wav", "cancel.wav", "error.wav"
])
let sounds = makeSounds()
precondition(sounds.menu.items.map(\.title) == ["Classic", "Arcade"])
precondition(checked(sounds) == ["Classic"])
for (index, prefix) in ["", "arcade-"].enumerated() {
    let name = sounds.menu.items[index].title
    sounds.menu.performActionForItem(at: index)
    precondition(checked(sounds) == [name])
    precondition(sounds.currentResource == prefix + "start")
    waitForRelease()
    precondition(sounds.currentResource == prefix + "stop")
    precondition(checked(makeSounds()) == [name])
    print("\(name) preview and saved selection passed")
}
sounds.menu.performActionForItem(at: 1)
precondition(sounds.currentResource == "arcade-start")
sounds.setDictating(true)
precondition(sounds.menu.items.allSatisfy { !$0.isEnabled })
precondition(sounds.currentResource == nil)
sounds.play(.start)
waitForRelease()
precondition(sounds.currentResource == "arcade-start")
sounds.play(.stop)
sounds.setDictating(true)
precondition(sounds.currentResource == "arcade-stop")
sounds.setDictating(false)
precondition(sounds.menu.items.allSatisfy { $0.isEnabled })
precondition(Sounds.Cue.cancel.resource(for: .arcade) == "cancel")
precondition(Sounds.Cue.error.resource(for: .arcade) == "error")
defaults.set("handheld", forKey: "dictationSounds")
precondition(checked(makeSounds()) == ["Classic"])
print("Preview cancellation, recording, fixed cues and default fallback passed")
