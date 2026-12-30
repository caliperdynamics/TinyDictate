import Foundation

func check(_ condition: @autoclosure () -> Bool, _ label: String) {
    if !condition() { fatalError("FAILED: \(label)") }
}

// 1. Catalog sanity checks
do {
    let ids = LanguagePackStore.catalog.map(\.id)
    check(Set(ids).count == ids.count, "catalog IDs are unique")
    check(ids.contains("en-ru-uk"), "catalog contains default pack")
    check(ids.contains("en-es-it-pt"), "catalog contains en-es-it-pt pack")
    check(ids.contains("fr-de"), "catalog contains fr-de pack")
    check(ids.contains("zh"), "catalog contains zh pack")
    for pack in LanguagePackStore.catalog {
        check(!pack.languages.isEmpty, "pack \(pack.id) has languages")
        check(pack.downloadURL.absoluteString.hasSuffix("/\(pack.id).tzf.gz"), "pack \(pack.id) URL format")
    }
}

// 2. Store resolution, gzip decompression, and removal
do {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("TinyDictateLangTest.\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let bundledURL = tmp.appendingPathComponent("bundled/model.tzf")
    try FileManager.default.createDirectory(at: bundledURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("bundled-model".utf8).write(to: bundledURL)

    let storage = tmp.appendingPathComponent("downloaded")
    let store = LanguagePackStore(storageDirectory: storage, bundledModelURL: bundledURL)
    let bundledLangs = ["en", "ru", "uk"]

    // Before downloading any packs
    check(store.downloadedPacks().isEmpty, "no downloaded packs initially")
    check(store.availableLanguages(bundledLanguages: bundledLangs) == ["en", "ru", "uk"], "only bundled langs initially")
    check(store.modelURL(for: "en", bundledLanguages: bundledLangs) == bundledURL, "en resolves to bundled")
    check(store.modelURL(for: "pt", bundledLanguages: bundledLangs) == nil, "pt unavailable before download")
    check(!store.downloadablePacks(bundledLanguages: bundledLangs).contains { $0.id == "en-ru-uk" }, "bundled pack excluded from downloadable")
    check(store.downloadablePacks(bundledLanguages: bundledLangs).contains { $0.id == "en-es-it-pt" }, "en-es-it-pt is downloadable")

    // Create a synthetic gzipped pack and test decompressGzip
    let rawInput = tmp.appendingPathComponent("raw.tzf")
    let gzInput = tmp.appendingPathComponent("raw.tzf.gz")
    let payload = Data("synthetic-tzf-payload-1234567890".utf8)
    try payload.write(to: rawInput)
    let gzipProc = Process()
    gzipProc.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
    gzipProc.arguments = ["-c", rawInput.path]
    FileManager.default.createFile(atPath: gzInput.path, contents: nil)
    let gzHandle = try FileHandle(forWritingTo: gzInput)
    gzipProc.standardOutput = gzHandle
    try gzipProc.run()
    gzipProc.waitUntilExit()
    try gzHandle.close()
    check(gzipProc.terminationStatus == 0, "gzip creation succeeded")

    let ptPack = LanguagePackStore.catalog.first { $0.id == "en-es-it-pt" }!
    let dest = store.localURL(for: ptPack)
    try LanguagePackStore.decompressGzip(from: gzInput, to: dest)
    let decompressed = try Data(contentsOf: dest)
    check(decompressed == payload, "decompressed payload matches")

    // After installing en-es-it-pt
    check(store.isDownloaded(ptPack), "pack marked as downloaded")
    check(store.modelURL(for: "pt", bundledLanguages: bundledLangs) == dest, "pt resolves to downloaded pack")
    check(store.modelURL(for: "en", bundledLanguages: bundledLangs) == bundledURL, "en still prefers bundled pack")
    let available = store.availableLanguages(bundledLanguages: bundledLangs)
    check(available.contains("pt") && available.contains("es") && available.contains("it"), "new languages available")
    check(available.filter { $0 == "en" }.count == 1, "no duplicate language codes")

    // Remove pack
    try store.remove(ptPack)
    check(!store.isDownloaded(ptPack), "pack removed")
    check(store.modelURL(for: "pt", bundledLanguages: bundledLangs) == nil, "pt unavailable after removal")
}

print("LanguagePacks tests passed")
