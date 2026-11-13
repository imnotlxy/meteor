// Checks for the plugin's Flutter-free logic, which `flutter test` cannot run.
// On a Mac, from packages/meteor_speech/darwin:
//   swiftc meteor_speech/Sources/meteor_speech/SpeechTranscriptAssembler.swift \
//     meteor_speech/Sources/meteor_speech/SpeechRecognitionLocale.swift \
//     meteor_speech/Sources/meteor_speech/RecognizableAudio.swift \
//     checks/main.swift -o /tmp/meteor-speech-checks && /tmp/meteor-speech-checks
import Foundation

var failures = 0

func check(
  _ name: String,
  locale: String = "en-US",
  _ results: [(String, TimeInterval, TimeInterval)],
  equals expected: String
) {
  var assembler = SpeechTranscriptAssembler(locale: Locale(identifier: locale))
  for (text, start, end) in results {
    assembler.add(text, from: start, to: end)
  }
  if assembler.text != expected {
    failures += 1
    print("FAIL \(name): got \"\(assembler.text)\", expected \"\(expected)\"")
  }
}

check(
  "utterances of a long recording are joined",
  [("one", 0, 4), ("two", 5, 9), ("three", 10, 14)],
  equals: "one two three"
)
check(
  "unspaced languages join without a space",
  locale: "zh-CN",
  [("你好", 0, 2), ("世界", 3, 5)],
  equals: "你好世界"
)
check(
  "Japanese joins without a space too",
  locale: "ja_JP",
  [("こんにちは", 0, 2), ("世界", 3, 5)],
  equals: "こんにちは世界"
)
check(
  "a tag naming a script still counts",
  locale: "zh-Hant-HK",
  [("你好", 0, 2), ("世界", 3, 5)],
  equals: "你好世界"
)
check(
  "a revision whose start moved replaces the utterance",
  [("hello world", 0, 1), ("hello world!", 0.1, 1.1)],
  equals: "hello world!"
)
check(
  "a repeated final is not doubled",
  [("one", 0, 4), ("two", 5, 9), ("two", 5, 9)],
  equals: "one two"
)
check(
  "a cumulative result replaces the utterances it covers",
  [("one", 0, 4), ("two", 5, 9), ("one two", 0, 9)],
  equals: "one two"
)
check(
  "a cumulative result starting late still covers earlier utterances",
  [("one", 0.5, 4), ("two", 5, 9), ("one two", 0.2, 9.5)],
  equals: "one two"
)
check(
  "a growing result keeps growing",
  [("one", 0, 4), ("one two", 0, 9), ("one two three", 0, 14)],
  equals: "one two three"
)
check(
  "the final holding only the last utterance keeps the rest",
  [("one", 0, 4), ("two", 5, 9), ("three", 10, 14), ("three.", 10, 14)],
  equals: "one two three."
)
check(
  "neighbours overlapping at their edges both stay",
  [("one", 0, 5.02), ("two", 5, 9)],
  equals: "one two"
)
check(
  "an earlier utterance arriving late is placed in order",
  [("two", 5, 9), ("one", 0, 4)],
  equals: "one two"
)
check(
  "a result without timing replaces everything",
  [("one", 0, 4), ("two", 5, 9), ("one two", 0, 0)],
  equals: "one two"
)
check(
  "repeated results without timing are not doubled",
  [("one", 0, 0), ("one two", 0, 0)],
  equals: "one two"
)
check(
  "an empty revision removes the utterance",
  [("one", 0, 4), ("", 0, 4)],
  equals: ""
)

check(
  "an empty final without timing keeps the transcript",
  [("one", 0, 4), ("two", 5, 9), ("", 0, 0)],
  equals: "one two"
)

let recognizers = ["de-AT", "de-CH", "de-DE", "en-GB", "en-US", "fr-CA", "zh-CN", "zh-HK", "zh-TW", "yue-CN"]

func checkLocale(_ name: String, _ tag: String, among supported: [String] = recognizers, equals expected: String?) {
  let resolved = SpeechRecognitionLocale.resolve(tag, among: supported)
  if resolved != expected {
    failures += 1
    print("FAIL \(name): got \(resolved ?? "nil"), expected \(expected ?? "nil")")
  }
}

checkLocale("a tag's region is kept", "en-GB", equals: "en-GB")
checkLocale("so is one written with an underscore", "en_GB", equals: "en-GB")
checkLocale("a bare language gets its usual region", "en", equals: "en-US")
checkLocale("or the one named like the language", "de", equals: "de-DE")
checkLocale("or the first there is", "fr", equals: "fr-CA")
checkLocale("an unknown region falls back the same way", "en-AU", equals: "en-US")
checkLocale("a recognizer of another language is never taken", "ja", equals: nil)
checkLocale("nor one for an empty tag", "", equals: nil)
checkLocale("simplified Chinese is spoken in China", "zh-Hans", equals: "zh-CN")
checkLocale("traditional Chinese in Taiwan", "zh-Hant", equals: "zh-TW")
checkLocale("or in Hong Kong when it says so", "zh-Hant-HK", equals: "zh-HK")
checkLocale("a Chinese region without a script is kept", "zh-HK", equals: "zh-HK")
checkLocale("bare Chinese is the mainland's", "zh", equals: "zh-CN")
checkLocale("so is Chinese of a region without a recognizer", "zh-MO", equals: "zh-CN")
checkLocale("a region the tag overrides is the override", "en-US@rg=gbzzzz", equals: "en-GB")
checkLocale("Cantonese is not Chinese", "yue", equals: "yue-CN")
checkLocale(
  "recognizers written with underscores are found",
  "en", among: ["en_GB", "en_US"],
  equals: "en_US"
)

func expect(_ name: String, _ condition: Bool) {
  if !condition {
    failures += 1
    print("FAIL \(name)")
  }
}

let cache = FileManager.default.temporaryDirectory
  .appendingPathComponent("meteor-speech-checks-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
let recording = Data([1, 2, 3])

let named = cache.appendingPathComponent("voice.OGG")
try! recording.write(to: named)
let inPlace = try! RecognizableAudio(at: named, named: "ogg")
expect("a file named for its type is read in place", inPlace.url == named)
inPlace.discard()
expect("and stays in the cache", FileManager.default.fileExists(atPath: named.path))

let misnamed = cache.appendingPathComponent("voice.opus")
try! recording.write(to: misnamed)
let clone = try! RecognizableAudio(at: misnamed, named: "ogg")
expect("a file named otherwise is cloned under its type", clone.url.pathExtension == "ogg")
expect("the clone holds the recording", (try? Data(contentsOf: clone.url)) == recording)
clone.discard()
expect("the clone goes away", !FileManager.default.fileExists(atPath: clone.url.path))
expect("the cached file does not", FileManager.default.fileExists(atPath: misnamed.path))

let unnamed = cache.appendingPathComponent("voice")
try! recording.write(to: unnamed)
let unnamedClone = try! RecognizableAudio(at: unnamed, named: "m4a")
expect("a file without an extension is cloned too", unnamedClone.url != unnamed)
unnamedClone.discard()

expect(
  "a missing file cannot be read",
  (try? RecognizableAudio(at: cache.appendingPathComponent("gone.ogg"), named: "ogg")) == nil
)
try? FileManager.default.removeItem(at: cache)

print(failures == 0 ? "all checks passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
