import Foundation

/// Metadata for a downloadable tinyasr language pack from github.com/dkaraush/tinyasr.
struct LanguagePack: Equatable, Hashable {
    let id: String
    let languages: [String]

    var fileName: String { "\(id).tzf" }

    var downloadURL: URL {
        URL(string: "https://raw.githubusercontent.com/dkaraush/tinyasr/main/models/\(id).tzf.gz")!
    }

    func displayName(locale: Locale = .current) -> String {
        languages.map { Self.languageName(for: $0, locale: locale) }.joined(separator: ", ")
    }

    static func languageName(for code: String, locale: Locale = .current) -> String {
        locale.localizedString(forLanguageCode: code)?.localizedCapitalized ?? code
    }
}

/// Manages bundled and user-downloaded tinyasr language packs.
final class LanguagePackStore {
    /// Official tinyasr model packs hosted in dkaraush/tinyasr/models/.
    static let catalog: [LanguagePack] = [
        LanguagePack(id: "en-ru-uk", languages: ["en", "ru", "uk"]),
        LanguagePack(id: "en-es-it-pt", languages: ["en", "es", "it", "pt"]),
        LanguagePack(id: "fr-de", languages: ["fr", "de"]),
        LanguagePack(id: "nl-sv-no-da-is-af", languages: ["nl", "sv", "no", "da", "is", "af"]),
        LanguagePack(id: "pl-cs-sk", languages: ["pl", "cs", "sk"]),
        LanguagePack(id: "zh", languages: ["zh"]),
        LanguagePack(id: "ja", languages: ["ja"]),
        LanguagePack(id: "ko", languages: ["ko"]),
        LanguagePack(id: "ar", languages: ["ar"]),
        LanguagePack(id: "hi-mr-ur", languages: ["hi", "mr", "ur"]),
        LanguagePack(id: "tr-az", languages: ["tr", "az"]),
        LanguagePack(id: "id-ms", languages: ["id", "ms"]),
        LanguagePack(id: "vi", languages: ["vi"]),
        LanguagePack(id: "th-lo", languages: ["th", "lo"]),
        LanguagePack(id: "bg-sr-hr-bs-sl-mk", languages: ["bg", "sr", "hr", "bs", "sl", "mk"]),
        LanguagePack(id: "ro-sq", languages: ["ro", "sq"]),
        LanguagePack(id: "hu-fi-et", languages: ["hu", "fi", "et"]),
        LanguagePack(id: "lt-lv", languages: ["lt", "lv"]),
        LanguagePack(id: "el", languages: ["el"]),
        LanguagePack(id: "he", languages: ["he"]),
        LanguagePack(id: "fa", languages: ["fa"]),
        LanguagePack(id: "en-fa", languages: ["en", "fa"]),
        LanguagePack(id: "yue", languages: ["yue"]),
        LanguagePack(id: "bn", languages: ["bn"]),
        LanguagePack(id: "gu-bn-pa-si-or-as", languages: ["gu", "bn", "pa", "si", "or", "as"]),
        LanguagePack(id: "ta-te-kn-ml", languages: ["ta", "te", "kn", "ml"]),
        LanguagePack(id: "be", languages: ["be"]),
        LanguagePack(id: "ka-hy", languages: ["ka", "hy"]),
        LanguagePack(id: "kk-ky", languages: ["kk", "ky"]),
        LanguagePack(id: "uz", languages: ["uz"]),
        LanguagePack(id: "tk", languages: ["tk"]),
        LanguagePack(id: "tg", languages: ["tg"]),
        LanguagePack(id: "tt-ba", languages: ["tt", "ba"]),
        LanguagePack(id: "mn", languages: ["mn"]),
        LanguagePack(id: "ku", languages: ["ku"]),
        LanguagePack(id: "my", languages: ["my"]),
        LanguagePack(id: "en-km", languages: ["en", "km"]),
        LanguagePack(id: "am", languages: ["am"]),
    ]

    enum PackError: LocalizedError {
        case httpStatus(Int)
        case decompressionFailed

        var errorDescription: String? {
            switch self {
            case .httpStatus(let code):
                return "Download failed with HTTP status \(code)."
            case .decompressionFailed:
                return "Downloaded model file could not be decompressed."
            }
        }
    }

    let storageDirectory: URL
    let bundledModelURL: URL

    init(storageDirectory: URL? = nil, bundledModelURL: URL) {
        if let storageDirectory {
            self.storageDirectory = storageDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.storageDirectory = appSupport.appendingPathComponent("TinyDictate/models", isDirectory: true)
        }
        self.bundledModelURL = bundledModelURL
    }

    func localURL(for pack: LanguagePack) -> URL {
        storageDirectory.appendingPathComponent(pack.fileName)
    }

    func isDownloaded(_ pack: LanguagePack) -> Bool {
        FileManager.default.fileExists(atPath: localURL(for: pack).path)
    }

    func downloadedPacks() -> [LanguagePack] {
        Self.catalog.filter { isDownloaded($0) }
    }

    /// Packs that offer at least one language not already covered by `bundledLanguages` or downloaded packs.
    func downloadablePacks(bundledLanguages: [String]) -> [LanguagePack] {
        let bundledSet = Set(bundledLanguages)
        return Self.catalog.filter { pack in
            if isDownloaded(pack) { return false }
            // Skip packs whose entire language set is already provided by the bundled model.
            return !Set(pack.languages).isSubset(of: bundledSet)
        }
    }

    /// All languages currently available across the bundled model and downloaded packs.
    func availableLanguages(bundledLanguages: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for code in bundledLanguages {
            if seen.insert(code).inserted { result.append(code) }
        }
        for pack in downloadedPacks() {
            for code in pack.languages {
                if seen.insert(code).inserted { result.append(code) }
            }
        }
        return result
    }

    /// Resolves which `.tzf` file to load for `language`.
    /// Prefers the bundled model when it supports the language, otherwise uses a downloaded pack.
    func modelURL(for language: String, bundledLanguages: [String]) -> URL? {
        if bundledLanguages.contains(language), FileManager.default.fileExists(atPath: bundledModelURL.path) {
            return bundledModelURL
        }
        if let pack = downloadedPacks().first(where: { $0.languages.contains(language) }) {
            return localURL(for: pack)
        }
        return nil
    }

    /// Downloads a `.tzf.gz` pack, decompresses it atomically into `storageDirectory`, and returns the `.tzf` URL.
    func download(_ pack: LanguagePack, session: URLSession = .shared) async throws -> URL {
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let (tempGZ, response) = try await session.download(from: pack.downloadURL)
        defer { try? FileManager.default.removeItem(at: tempGZ) }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw PackError.httpStatus(http.statusCode)
        }
        let destination = localURL(for: pack)
        try Self.decompressGzip(from: tempGZ, to: destination)
        return destination
    }

    func remove(_ pack: LanguagePack) throws {
        let url = localURL(for: pack)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Decompresses a `.gz` file to `destination` via a sibling temporary file so partial writes never remain.
    static func decompressGzip(from source: URL, to destination: URL) throws {
        let dir = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tempOut = dir.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        FileManager.default.createFile(atPath: tempOut.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: tempOut) }

        let outHandle = try FileHandle(forWritingTo: tempOut)
        defer { try? outHandle.close() }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        proc.arguments = ["-dc", source.path]
        proc.standardOutput = outHandle
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        try outHandle.synchronize()
        try outHandle.close()

        guard proc.terminationStatus == 0 else {
            throw PackError.decompressionFailed
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: tempOut.path)
        guard let size = attrs[.size] as? NSNumber, size.int64Value > 0 else {
            throw PackError.decompressionFailed
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: tempOut, to: destination)
    }
}
