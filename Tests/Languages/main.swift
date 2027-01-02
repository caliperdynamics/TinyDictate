import AppKit

let args = CommandLine.arguments
let root = URL(fileURLWithPath: args[1])
let resources = root.appendingPathComponent("resources")
let directory = root.appendingPathComponent("packs")
let store = try PackStore(resources: resources, directory: directory, version: tinyasr_version())
let old = try PackStore(resources: resources, directory: directory, version: 9)
precondition(old.packs.isEmpty)
let codes = store.packs.flatMap(\.languages)
precondition(Set(codes).count == 94 && store.packs.count == 37)
precondition(store.pack(for: "sr_latn")?.id == "bg-sr-hr-bs-sl-mk")
precondition(store.pack(for: "hi-Deva")?.id == store.pack(for: "ur")?.id)
precondition(Set(codes.map(LanguagePack.name)).count == codes.count)
let model = try store.load(nil, threads: 2, beam: 16)
precondition(model.languages == ["en"])
let missing = try store.loadFallback(for: "hi", bundled: false, threads: 2, beam: 16)
precondition(missing == nil)
let english = try store.loadFallback(for: "en", bundled: true, threads: 2, beam: 16)
precondition(english?.languages == ["en"])
let fresh = LanguageLibrary(store: store, bundled: model.languages, selected: "en")
precondition(fresh.available == ["en"] && fresh.menuLanguages() == ["en"])
precondition(fresh.optionalPacks.flatMap(\.languages).count == 93)
let eastern = fresh.optionalPacks.first { $0.languages.contains("ru") }!
precondition(eastern.languages == ["ru", "uk"])
precondition(!fresh.optionalPacks.contains { $0.languages.contains("en") })
let test = store.pack(for: "hi")!
let remote = args.contains("--russian") ? eastern : test
do {
    try store.install(test, archive: resources.appendingPathComponent("LanguagePacks.json"))
    fatalError("Accepted a corrupt archive")
} catch PackStore.Failure.invalid {}
precondition(!store.installed(test))
for pack in store.packs {
    if args.contains("--download") {
        guard pack.id == remote.id else { continue }
        let library = LanguageLibrary(store: store, bundled: model.languages, selected: "en")
        _ = NSApplication.shared
        let panel = LanguageWindow(library: library)
        library.download(remote)
        let first = library.downloading!
        panel.contentView?.layoutSubtreeIfNeeded()
        while library.downloading != nil && first.received == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        library.cancel()
        while library.downloading != nil { try await Task.sleep(for: .milliseconds(20)) }
        precondition(library.error == nil && !store.installed(pack), "Cancellation did not clean up")
        library.download(remote)
        let progress = library.downloading!
        precondition(first !== progress && progress.received == 0)
        var samples = [Int64]()
        let observation = progress.$received.sink { samples.append($0) }
        while library.downloading != nil { try await Task.sleep(for: .milliseconds(50)) }
        observation.cancel()
        panel.close()
        fputs("Transfer \(samples.count) updates, first \(samples.prefix(3)), last \(samples.suffix(2)), error \(library.error ?? "none")\n", stderr)
        precondition(library.error == nil, library.error ?? "")
        print("Progress samples", samples.count, "last", samples.last ?? -1)
        precondition(samples.first == 0 && samples.last == Int64(pack.bytes))
        precondition(samples == samples.sorted() && samples.count > 2, "Missing intermediate download progress")
        precondition(library.downloaded == remote.names)
    } else {
        try store.install(pack, archive: URL(fileURLWithPath: args[2]).appendingPathComponent(pack.id + ".tzf.gz"))
    }
    precondition(store.installed(pack))
    if pack.id == test.id {
        let fallback = try store.loadFallback(for: "hi", bundled: false, threads: 2, beam: 16)
        precondition(fallback?.languages.contains("hi") == true)
        let library = LanguageLibrary(store: store, bundled: model.languages, selected: "en")
        precondition(library.available.contains("hi-Deva") && library.available.contains("ur"))
        precondition(library.canRemove(pack))
        let suite = "LanguageMenu." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        precondition(library.menuLanguages(defaults: defaults).count == 3)
        for code in ["hi", "ur", "hi", "mr"] { library.recordSelection(code, defaults: defaults) }
        precondition(library.menuLanguages(defaults: defaults) == ["mr", "hi", "ur"])
        precondition(library.available.count > 3)
        precondition(defaults.string(forKey: "lang") == "mr")
        precondition(library.isActive(pack) && library.canRemove(pack))
        let reloaded = LanguageLibrary(store: store, bundled: model.languages, selected: "mr")
        precondition(reloaded.menuLanguages(defaults: defaults) == ["mr", "hi", "ur"])
        defaults.set(["absent", "hi", "hi"], forKey: "recentLanguages")
        precondition(reloaded.menuLanguages(defaults: defaults) == ["mr", "hi", model.languages[0]])
        precondition(reloaded.available.contains("mr") && reloaded.canRemove(pack))
        _ = NSApplication.shared
        let window = LanguageWindow(library: library)
        window.contentView?.layoutSubtreeIfNeeded()
        precondition(window.contentView != nil)
        window.close()
    }
    let t = try store.load(pack, threads: 2, beam: 16)
    for code in pack.languages {
        let stream = t.startLive(lang: code)
        precondition(stream != nil, "Missing \(code)")
        _ = stream?.finish()
    }
    if pack.id == eastern.id {
        fresh.refresh()
        precondition(fresh.available == ["en", "ru", "uk"])
        precondition(fresh.canRemove(eastern) && !fresh.isActive(eastern))
        fresh.selected = "uk"
        precondition(fresh.isActive(eastern))
        fresh.select = { code, complete in
            precondition(code == "en" && store.installed(eastern))
            fresh.selected = code
            complete?()
        }
        fresh.removeConfirmed(eastern)
        precondition(fresh.selected == "en" && fresh.available == ["en"])
        precondition(!store.installed(eastern))
        let english = try store.load(nil, threads: 2, beam: 16)
        precondition(english.languages == ["en"])
        print("Verified Russian and Ukrainian install, active removal and English fallback")
        continue
    }
    try Data("broken".utf8).write(to: store.file(pack))
    do {
        _ = try store.load(pack, threads: 2, beam: 16)
        fatalError("Accepted a corrupt cached model")
    } catch PackStore.Failure.invalid {}
    if pack.id == test.id {
        let library = LanguageLibrary(store: store, bundled: model.languages, selected: "hi")
        precondition(!library.canRemove(store.pack(for: "en")!))
        library.removeConfirmed(pack)
        precondition(store.installed(pack), "Keep active pack if fallback fails")
        library.selected = "en"
        library.switching = true
        library.removeConfirmed(pack)
        precondition(store.installed(pack), "Cannot remove a pack during a switch")
        library.switching = false
        var refreshed = false
        library.changed = { refreshed = true }
        library.removeConfirmed(pack)
        precondition(refreshed && !store.installed(pack))
        precondition(library.available == model.languages && !library.canRemove(pack))
        print("Shared pack removal, active pack protection and menu refresh passed")
    } else {
        try FileManager.default.removeItem(at: store.file(pack))
    }
    print("Verified", pack.id, pack.languages.count)
}
let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
precondition(files.isEmpty)
