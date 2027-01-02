import Foundation
import CryptoKit

struct LanguagePack: Decodable, Identifiable {
    let id: String
    let version: UInt32
    let languages: [String]
    let bytes: Int
    let archive: String
    let digest: String

    var size: String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
    var names: String {
        var seen = Set<String>()
        return languages.compactMap { code in
            let base = String(code.prefix { $0 != "-" })
            return seen.insert(base).inserted ? Self.name(base) : nil
        }.joined(separator: ", ")
    }

    static func key(_ code: String) -> String {
        code.lowercased().replacingOccurrences(of: "_", with: "-")
    }

    static func name(_ code: String) -> String {
        let parts = code.replacingOccurrences(of: "_", with: "-").split(separator: "-", maxSplits: 1)
        guard let first = parts.first else { return code }
        let locale = Locale.current
        let base = locale.localizedString(forLanguageCode: String(first)) ?? String(first)
        guard parts.count == 2 else { return base }
        let suffix = String(parts[1])
        let detail: String
        if suffix == "Latin-Russian" { detail = "Latin, Russian" }
        else if suffix.count == 2 { detail = locale.localizedString(forRegionCode: suffix) ?? suffix }
        else if suffix.count == 4 { detail = locale.localizedString(forScriptCode: suffix.capitalized) ?? suffix }
        else { detail = suffix }
        return "\(base) (\(detail))"
    }
}

// Stream response chunks so progress is available even without a Content-Length header.
private final class PackTransfer: NSObject, URLSessionDataDelegate {
    let chunks = AsyncThrowingStream<Data, Error>.makeStream()

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            chunks.continuation.finish(throwing: PackStore.Failure.download)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        chunks.continuation.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        chunks.continuation.finish(throwing: error)
    }
}

struct PackStore {
    struct Catalog: Decodable {
        let revision: String
        let packs: [LanguagePack]
    }
    enum Failure: LocalizedError {
        case invalid, download
        var errorDescription: String? {
            switch self {
            case .invalid: return "The language pack failed verification. Remove the damaged pack if installed and download it again."
            case .download: return "The language pack could not be downloaded. Check your connection and try again."
            }
        }
    }

    let directory: URL
    let resources: URL
    let packs: [LanguagePack]
    private let revision: String

    init(resources: URL, directory: URL, version: UInt32) throws {
        self.resources = resources
        self.directory = directory
        let data = try Data(contentsOf: resources.appendingPathComponent("LanguagePacks.json"))
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        revision = catalog.revision
        var seen = Set<String>()
        packs = catalog.packs.filter { $0.version <= version }.sorted { $0.version > $1.version }.compactMap { pack in
            let codes = pack.languages.filter { seen.insert(LanguagePack.key($0)).inserted }
            guard !codes.isEmpty else { return nil }
            return LanguagePack(id: pack.id, version: pack.version, languages: codes,
                                bytes: pack.bytes, archive: pack.archive, digest: pack.digest)
        }
    }

    func file(_ pack: LanguagePack) -> URL {
        directory.appendingPathComponent("\(pack.id)-\(pack.digest).tzf")
    }

    func installed(_ pack: LanguagePack) -> Bool {
        FileManager.default.fileExists(atPath: file(pack).path)
    }

    func pack(for code: String) -> LanguagePack? {
        packs.first { $0.languages.contains { LanguagePack.key($0) == LanguagePack.key(code) } }
    }

    private func verify(_ url: URL, digest: String) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else {
            throw Failure.invalid
        }
    }

    func load(_ pack: LanguagePack?, threads: UInt32, beam: UInt32) throws -> Transcriber {
        let dir = resources.appendingPathComponent("models")
        let path = pack.map(file) ?? dir.appendingPathComponent("model.tzf")
        if let pack { try verify(path, digest: pack.digest) }
        let model = Transcriber(modelPath: path.path, vadPath: dir.appendingPathComponent("silero_vad.onnx").path,
                                paraPath: dir.appendingPathComponent("tinypar.tpar").path, threads: threads, beam: beam)
        let codes = Set(model.languages.map(LanguagePack.key))
        guard !codes.isEmpty, pack?.languages.allSatisfy({ codes.contains(LanguagePack.key($0)) }) ?? true
        else { throw Failure.invalid }
        return model
    }

    func loadFallback(for code: String, bundled: Bool, threads: UInt32, beam: UInt32) throws -> Transcriber? {
        let target = bundled ? nil : pack(for: code)
        guard bundled || target.map(installed) == true else { return nil }
        let decoder = try load(target, threads: threads, beam: beam)
        return decoder.languages.contains(code) ? decoder : nil
    }

    func download(_ pack: LanguagePack, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let url = URL(string: "https://raw.githubusercontent.com/dkaraush/tinyasr/\(revision)/models/\(pack.id).tzf.gz")!
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gz")
        guard FileManager.default.createFile(atPath: archive.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? FileManager.default.removeItem(at: archive) }
        let output = try FileHandle(forWritingTo: archive)
        defer { try? output.close() }
        let transfer = PackTransfer()
        let session = URLSession(configuration: .ephemeral, delegate: transfer, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        try Task.checkCancellation()
        session.dataTask(with: url).resume()
        var received: Int64 = 0
        for try await chunk in transfer.chunks.stream {
            try Task.checkCancellation()
            received += Int64(chunk.count)
            guard received <= pack.bytes else { throw Failure.invalid }
            try output.write(contentsOf: chunk)
            progress(received)
        }
        try Task.checkCancellation()
        guard received == pack.bytes else { throw Failure.invalid }
        try install(pack, archive: archive)
    }

    // Authenticate the compressed bytes before handing them to gzip. Publish only a
    // complete, verified model, using a temporary file on the destination volume.
    func install(_ pack: LanguagePack, archive: URL) throws {
        try Task.checkCancellation()
        try verify(archive, digest: pack.archive)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let temp = directory.appendingPathComponent(UUID().uuidString + ".partial")
        defer { try? fm.removeItem(at: temp) }
        guard fm.createFile(atPath: temp.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: temp)
        defer { try? output.close() }
        let gzip = Process()
        gzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gzip.arguments = ["-dc", archive.path]
        gzip.standardOutput = output
        try gzip.run()
        gzip.waitUntilExit()
        guard gzip.terminationStatus == 0 else { throw Failure.invalid }
        try verify(temp, digest: pack.digest)
        try Task.checkCancellation()
        try fm.moveItem(at: temp, to: file(pack))
    }
}
