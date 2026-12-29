import Foundation

func check(_ condition: @autoclosure () -> Bool, _ label: String) {
    if !condition() { fatalError(label) }
}

func testDecisions() {
    let tiny = "Change the maneuver icon."
    let apple = "Change the menu bar icon."
    func resolve(_ a: String, _ b: String, _ verdict: Recognition.Route = .apple) -> Recognition {
        SmartDictation.reconcile(tiny: a, apple: b, deadline: .now() + 1) { verdict }
    }
    check(resolve(tiny, apple).text == apple, "second candidate")
    check(resolve(tiny, apple).alternative == tiny, "alternate when Apple wins")
    check(resolve(tiny, apple, .first).text == tiny, "first candidate")
    check(resolve(tiny, apple, .uncertain).text == tiny, "abstention")
    check(resolve("Ship it.", "ship it!").route == .agree, "ignore punctuation")
    check(resolve("Do not ship.", "Do ship.").route == .protected, "negation")
    check(resolve("It’s twenty.", "It's thirty.").route == .protected, "quantity")
    check(resolve("Call 123.", "Call 456.").route == .protected, "digits")
    check(resolve("Please open the app", "Open the app").route == .protected, "dropped prefix")
    check(resolve("Ship it", "Ship it today").route == .protected, "extra suffix")
    let known = SmartDictation.reconcile(tiny: "Open TinyDictate", apple: "Open tiny dictate",
                                         deadline: .now() + 1, vocabulary: ["TinyDictate"]) { .apple }
    check(known.route == .protected, "preserve personal spelling")
    check(resolve("Send a pull request", "Send a full request").route == .protected, "unsupported substitution")
    let supported = SmartDictation.reconcile(tiny: "Send a pool request", apple: "Send a pull request",
                                             deadline: .now() + 1, context: "pull requests") { .apple }
    check(supported.text == "Send a pull request", "document corroboration")
    check(resolve("", apple).route == .guarded, "empty speech")
    check(resolve(tiny, String(repeating: "a", count: 1201)).route == .guarded, "length")
    let fallback = SmartDictation.reconcile(tiny: tiny, apple: apple, deadline: .now() + 1) {
        throw CancellationError()
    }
    check(fallback.route == .judgeFallback && fallback.text == tiny, "failure")
    let late = SmartDictation.reconcile(tiny: tiny, apple: apple, deadline: .now() + 0.03) {
        try await Task.sleep(nanoseconds: 500_000_000)
        return .apple
    }
    check(late.text == tiny && late.judgeTime < 0.3, "deadline")
    for (enabled, language) in [(true, "ru"), (false, "en")] {
        let r = SmartDictation.recognize(samples: [0], language: language, enabled: enabled, context: "") { tiny }
        check(r.text == tiny && r.route == .tiny, "opt-out or unsupported locale")
    }
}

func testVocabulary() {
    func term(_ old: String, _ new: String, _ alt: String? = nil) -> String? {
        Vocabulary.correction(original: old, edited: new, alternative: alt)
    }
    check(term("Open tiny dictate.", "Open TinyDictate.") == "TinyDictate", "spelling")
    check(term("Open github", "Open GitHub") == "GitHub", "capitalization")
    let a = "Change the maneuver icon."
    let b = "Change the menu bar icon."
    check(term(a, b, b) == "menu bar", "corroborating ASR")
    check(term(a, b) == nil, "unconfirmed rewrite")
    check(term(a, "Delete the file.") == nil, "change of mind")
    check(term(a, "") == nil, "deletion")
    check(term(a, a + " And keep typing.") == nil, "new typing")
    check(term(a, "Change the 123 icon.", "Change the 123 icon.") == nil, "digits")
    check(term("Thank you.", "thank you.") == nil, "sentence case")
    let name = "TinyDictateTests." + UUID().uuidString
    let defaults = UserDefaults(suiteName: name)!
    defer { defaults.removePersistentDomain(forName: name) }
    let vocabulary = Vocabulary(defaults: defaults)
    vocabulary.record("TinyDictate")
    vocabulary.record("TinyDictate")
    check(vocabulary.active.isEmpty, "pending")
    vocabulary.record("TinyDictate")
    check(Vocabulary(defaults: defaults).active == ["TinyDictate"], "persisted")
    vocabulary.remove("TinyDictate")
    check(Vocabulary(defaults: defaults).counts.isEmpty, "forget")
    let watch = CorrectionWatch()
    var field: String? = "Open tiny dictate."
    func wait(_ seconds: Double) { RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds)) }
    func paste() {
        watch.pasted(insertion: "Open tiny dictate.", alternative: nil, vocabulary: vocabulary) { _ in field }
        wait(0.35)
    }
    paste()
    field = "Open TinyDictate."
    watch.input()
    watch.input()
    wait(1.35)
    check(vocabulary.counts["TinyDictate"] == 1, "only one observation per paste")
    watch.input()
    wait(1.35)
    check(vocabulary.counts["TinyDictate"] == 1, "cannot count one paste twice")
    paste() // initial field no longer matches the insertion
    watch.input()
    wait(1.35)
    check(vocabulary.counts["TinyDictate"] == 1, "unverified paste")
    field = "Open tiny dictate."
    paste()
    field = "Open TinyDictate."
    watch.input()
    watch.reset()
    wait(1.35)
    check(vocabulary.counts["TinyDictate"] == 1, "cancelled observation")
    for i in 0...40 { vocabulary.record("term\(i)") }
    check(vocabulary.counts.count == 32, "cap")
}

testDecisions()
testVocabulary()
print("Decision and vocabulary tests passed")
if CommandLine.arguments.contains("--live"), #available(macOS 26, *) {
    Task.detached {
        do {
            let cases = [
                ("Change the menu bar icon.", "Change the maneuver icon.", "macOS interface design"),
                ("It was a tricky maneuver.", "It was a tricky menu bar.", "Driving lesson"),
                ("Open SwiftUI in Xcode.", "Open Swift UE in the code.", ""),
                ("Send a pull request.", "Send a pool request.", ""),
                ("Please review the pull request and merge it after the tests pass.",
                 "Please review the pool request and merge it after the tests pass.", ""),
                ("We shipped the new SwiftUI interface for Xcode yesterday.",
                 "We shipped the new Swift QI interface for X code yesterday.", ""),
                ("Turn on the kitchen lights.", "Turn on the kitchen flights.", ""),
                ("I need to book a flight.", "I need to book a light.", ""),
                ("The quick brown fox jumps over the lazy dog.", "The quick brown fox jumps over the lazy dogs.", "")
            ]
            var correct = 0
            for (expected, other, context) in cases {
                for (a, b) in [(expected, other), (other, expected)] {
                    let verdict = try await AppleEngines.choose(a, b, context: context, vocabulary: [])
                    if verdict == (a == expected ? .first : .apple) { correct += 1 }
                    else { print("Expected \(expected), got \(verdict.rawValue) with first candidate \(a)") }
                }
            }
            print("Live judge: \(correct)/\(2 * cases.count) expected decisions")
            if correct != 2 * cases.count { exit(1) }
            exit(0)
        } catch { print(error); exit(1) }
    }
    dispatchMain()
}
