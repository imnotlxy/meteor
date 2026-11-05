// Checks for the plugin's Flutter-free logic, which `flutter test` cannot run.
// On a Mac, from packages/meteor_speech/darwin:
//   swiftc meteor_speech/Sources/meteor_speech/SpeechTranscriptAssembler.swift \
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

print(failures == 0 ? "all checks passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
