// Compiled after Bench.swift by run.sh. Keep hypotheses and scores for paired analysis.
private struct Score: Codable {
    let text: String
    let ms: Double
    let errors: Int
    let charErrors: Int
    init(_ text: String, _ ms: Double, _ ref: [String]) {
        self.text = text
        self.ms = ms
        let words = benchmarkWords(text, language: "en")
        errors = editDistance(ref, words)
        charErrors = editDistance(Array(ref.joined()), Array(words.joined()))
    }
}
private struct ResultRow: Codable {
    let category, id: String
    let seconds: Double
    let words, chars: Int
    let plain: Score
}
private func clockMS() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }
private func compare() throws {
    let args = CommandLine.arguments
    let dir = args[1]
    let model = Transcriber(modelPath: dir+"/model.tzf", vadPath: dir+"/silero_vad.onnx",
                            paraPath: dir+"/tinypar.tpar", threads: 4, beam: 16)
    let encoder = JSONEncoder()
    for path in args.dropFirst(2) {
        let cases = try loadManifest(URL(fileURLWithPath: path))
        for (index,item) in cases.enumerated() {
            precondition(item.language == "en" && !item.samples.isEmpty)
            let ref = benchmarkWords(item.reference, language: "en")
            precondition(!ref.isEmpty)
            let start = clockMS()
            let text = model.transcribe(item.samples, lang: "en") ?? ""
            let row = ResultRow(category: item.category, id: item.label, seconds: Double(item.samples.count)/16000,
                           words: ref.count, chars: ref.joined().count, plain: Score(text, clockMS()-start, ref))
            print(String(decoding: try encoder.encode(row), as: UTF8.self))
            fflush(stdout)
            if (index+1) % 50 == 0 { fputs("\(item.category) \(index+1)/\(cases.count)\n", stderr) }
        }
    }
}
try compare()
