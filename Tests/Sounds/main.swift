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
let outside = NSPoint(x: -100000, y: -100000)
var pointer = outside
let sounds = Sounds(defaults: defaults, bundle: bundle, pointerLocation: { pointer })
func point(in item: NSMenuItem) -> NSPoint {
    let row = item.view!
    return row.window!.convertPoint(toScreen: row.convert(NSPoint(x: 40, y: 15), to: nil))
}
precondition(sounds.menu.items.map(\.title) == ["Classic", "Arcade"])
precondition(checked(sounds) == ["Classic"])
func buttons(_ item: NSMenuItem) -> [NSButton] {
    item.view!.subviews.compactMap { $0 as? NSButton }
}
// Exercise the real AppKit tracking loop without moving the user's mouse.
var switched = false
var steps = [Timer]()
func at(_ delay: Double, _ action: @escaping () -> Void) {
    let timer = Timer(timeInterval: delay, repeats: false) { _ in action() }
    steps.append(timer)
    RunLoop.main.add(timer, forMode: .eventTracking)
}
at(0.15) { pointer = point(in: sounds.menu.items[0]) }
at(0.35) {
    precondition(sounds.currentResource == "start")
    pointer = point(in: sounds.menu.items[1])
}
at(0.55) {
    precondition(sounds.currentResource == "arcade-start")
    pointer = outside
}
at(0.75) { precondition(sounds.currentResource == nil) }
at(1.45) {
    precondition(sounds.currentResource == nil && checked(sounds) == ["Classic"])
    pointer = point(in: sounds.menu.items[1])
}
at(1.65) {
    precondition(sounds.currentResource == "arcade-start")
    switched = true
    sounds.menu.cancelTracking()
}
sounds.menu.popUp(positioning: sounds.menu.items[0], at: NSPoint(x: 120, y: 280), in: nil)
steps.forEach { $0.invalidate() }
precondition(switched && sounds.currentResource == nil)
pointer = outside
print("Hover, switch, exit, re-entry and dismissal passed")
// Run full-length previews independently of macOS dismissing a popup on outside input.
for index in [1, 0, 1] {
    let item = sounds.menu.items[index]
    let prefix = index == 0 ? "" : "arcade-"
    let previous = checked(sounds)
    let controls = buttons(item)
    precondition(controls.count == 2 && controls[0].frame.maxX <= controls[1].frame.minX)
    precondition(controls[1].accessibilityLabel() == "Preview " + item.title)
    sounds.menuWillOpen(sounds.menu)
    controls[1].performClick(nil)
    precondition(sounds.currentResource == prefix + "start")
    var heardRelease = false
    let observe = Timer(timeInterval: 0.02, repeats: true) { _ in
        if sounds.currentResource == prefix + "stop" { heardRelease = true }
    }
    RunLoop.main.add(observe, forMode: .common)
    RunLoop.main.run(until: Date().addingTimeInterval(1.4))
    observe.invalidate()
    precondition(heardRelease && sounds.currentResource == nil)
    precondition(checked(sounds) == previous && checked(makeSounds()) == previous)
    controls[0].performClick(nil)
    sounds.menuDidClose(sounds.menu)
    precondition(checked(sounds) == [item.title] && checked(makeSounds()) == [item.title])
    precondition(controls[0].state == .on && sounds.currentResource == nil)
    print("\(item.title) independent preview and saved selection passed")
}
buttons(sounds.menu.items[0])[1].performClick(nil)
precondition(sounds.currentResource == "start")
buttons(sounds.menu.items[1])[1].performClick(nil)
precondition(sounds.currentResource == "arcade-start")
sounds.setDictating(true)
precondition(sounds.menu.items.allSatisfy { !$0.isEnabled })
precondition(sounds.currentResource == nil)
precondition(sounds.menu.items.flatMap(buttons).allSatisfy { !$0.isEnabled })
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
