import Foundation

func check(_ condition: Bool, _ message: String) {
    if !condition { print("FAILED: \(message)"); exit(1) }
}

// Download handling, in a temporary home folder and without the network.
final class StubServer: URLProtocol {
    static var status = 200
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("not the model".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
if CommandLine.arguments.contains("--download") {
    check(!TextCleanup.installed, "the test home folder starts empty")
    URLProtocol.registerClass(StubServer.self)
    let cleanup = TextCleanup(defaults: UserDefaults(suiteName: "TinyDictateCleanupDownloadTests")!)
    check(!cleanup.enabled, "off without the model")
    for (status, expected) in [(200, TextCleanup.Failure.checksum), (404, .download)] {
        StubServer.status = status
        var result: Error??
        cleanup.download(progress: { _ in }) { precondition(Thread.isMainThread); result = .some($0) }
        check(cleanup.downloading, "download started")
        let limit = Date().addingTimeInterval(10)
        while result == nil, Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        check(result.flatMap { $0 } as? TextCleanup.Failure == expected, "HTTP \(status) reports \(expected)")
        check(!cleanup.downloading && !TextCleanup.installed && !cleanup.enabled, "a failed download installs nothing")
    }
    print("Damaged and failed downloads passed")
    exit(0)
}

// Text rules.
let paragraphs = "First one.\n\nSecond one.\nThird."
check(CleanupText.passages(paragraphs).map { $0.text + $0.separator }.joined() == paragraphs, "paragraphs survive")
let sentence = "This is a sentence with eight words here. "
let long = String(repeating: sentence, count: 100).trimmingCharacters(in: .whitespaces)
let parts = CleanupText.passages(long)
check(parts.count == 3 && parts.allSatisfy { CleanupText.wordCount($0.text) <= CleanupText.maxWords }, "long text is split")
check(parts.map { $0.text + $0.separator }.joined() == long, "splitting loses nothing")
check(CleanupText.plausible("", for: "Um, uh."), "fillers may vanish")
check(!CleanupText.plausible("", for: "Please send the file now."), "a sentence may not vanish")
check(!CleanupText.plausible("The capital of France is Paris, a city on the Seine.", for: "Capital of France?"), "answers are rejected")
check(CleanupText.plausible("Send it to Maria.", for: "Send it to John, actually no, send it to Maria."), "corrections are accepted")
check(!CleanupText.plausible("Short.", for: long), "losing a passage is rejected")
check(CleanupText.singleLine("One.\n\nTwo. \r\n Three.") == "One. Two. Three.", "no added line breaks")
let terms = ["OpenWhispr", "Caliper Dynamics", "iOS"]
check(CleanupText.restore(terms, in: "I use OpenWhisper daily.", from: "I use OpenWhispr daily.") == "I use OpenWhispr daily.", "respelled term")
check(CleanupText.restore(terms, in: "Ask Calliper Dynamics.", from: "Um, ask Caliper Dynamics.") == "Ask Caliper Dynamics.", "respelled phrase")
check(CleanupText.restore(terms, in: "Ask Maria.", from: "Ask OpenWhispr, no, Maria.") == "Ask Maria.", "a corrected-away term stays away")
check(CleanupText.restore(["Maria"], in: "Send it to Mario.", from: "Send it to Maria, no, Mario.") == "Send it to Mario.", "a similar name that was said stays")
check(CleanupText.restore(["startDictation"], in: "Rename StartDictation.", from: "Rename startDictation.") == "Rename startDictation.", "term case")
check(CleanupText.restore(terms, in: "Nothing here.", from: "Nothing here.") == "Nothing here.", "unrelated text")
print("Cleanup text rules passed")

guard TextCleanup.installed else { print("S1-mini is not installed; model tests skipped"); exit(0) }
let suite = "TinyDictateCleanupTests"
let defaults = UserDefaults(suiteName: suite)!
defaults.removePersistentDomain(forName: suite)
let cleanup = TextCleanup(defaults: defaults)
func clean(_ text: String, language: String = "en") -> (text: String, ms: Int) {
    var result: String?
    let started = Date()
    cleanup.clean(text, language: language) { precondition(Thread.isMainThread); result = $0 }
    while result == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
    return (result!, Int(Date().timeIntervalSince(started) * 1000))
}
let spoken = "Um, send it to John, actually no, send it to Maria by Friday."
check(clean(spoken).text == spoken, "text passes through before the model is ready")
check(cleanup.enabled, "on by default once the model is installed")
cleanup.load()
let deadline = Date().addingTimeInterval(30)
while clean(spoken).text == spoken, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
check(clean(spoken).text == "Send it to Maria by Friday.", "correction applied")
check(clean(spoken, language: "ru").text == spoken, "other languages are untouched")
check(clean("").text == "", "empty text")
let update = """
    So, um, the migration is mostly done. We moved the users table on Monday, sorry, on Tuesday, and uh, the orders \
    table is next. I still need to, I still need to check the indexes, because last time we forgot one and the site \
    was slow for 40 minutes. Can you ask Priya whether the staging backup is from this week?
    """
let topics = ["billing", "search", "the mobile app", "the help center", "onboarding", "the admin panel", "email", "reports"]
let talk = topics.enumerated().map { i, topic in
    "Okay, so the next topic is \(topic). Um, we had \(i + 3) open issues last week and, uh, \(i + 1) of them are fixed now. " +
    "I think we should, I think we should ask the team about \(topic) before we promise a date, because the customer is not happy yet."
}.joined(separator: " ")
for (name, text) in [("short", spoken), ("paragraph", update), ("two minutes", talk)] {
    let result = clean(text)
    print("\(name): \(CleanupText.wordCount(text)) words, \(result.ms) ms")
    if CommandLine.arguments.contains("--verbose") { print(result.text) }
    check(!result.text.lowercased().contains("uh,") && !result.text.lowercased().contains("um,"), "\(name): fillers removed")
    check(!result.text.contains { $0.isNewline }, "\(name): no added line breaks")
    check(name != "paragraph" || (result.text.contains("Tuesday") && !result.text.contains("Monday") && result.text.contains("40 minutes")), "paragraph facts")
    check(name != "two minutes" || topics.allSatisfy(result.text.contains), "no topic lost")
}
cleanup.enabled = false
check(clean(spoken).text == spoken, "off leaves text alone")
cleanup.enabled = true
let again = Date().addingTimeInterval(30)
while clean(spoken).text == spoken, Date() < again { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
check(clean(spoken).text == "Send it to Maria by Friday.", "back on")
var usage = rusage()
getrusage(RUSAGE_SELF, &usage)
print("peak memory \(usage.ru_maxrss / 1_048_576) MB")
defaults.removePersistentDomain(forName: suite)
print("S1-mini tests passed")
exit(0) // With the model loaded: this must not abort.
