import Foundation

/// Joins what a recognition task reports into one transcript. On-device
/// recognition delivers a long recording utterance by utterance, each in its
/// own non-final result, and the final result holds only the last of them.
/// Other paths report one growing result that covers everything before it.
/// A result therefore replaces the utterances of the same stretch of audio
/// and joins the others in time order.
struct SpeechTranscriptAssembler {
  private struct Utterance {
    let start: TimeInterval
    let end: TimeInterval
    let text: String

    /// Neighbouring utterances can touch or overlap slightly at their edges,
    /// and dropping one of them would lose speech, so only a result covering
    /// most of an utterance counts as the same audio.
    func isSameAudio(as other: Utterance) -> Bool {
      if start == other.start {
        return true
      }
      let overlap = min(end, other.end) - max(start, other.start)
      return overlap > 0 && overlap * 2 > min(end - start, other.end - other.start)
    }
  }

  private static let unspacedLanguages: Set<String> = ["ja", "th", "wuu", "yue", "zh"]

  private let separator: String
  private var utterances: [Utterance] = []

  init(locale: Locale) {
    let isUnspaced = locale.language.languageCode
      .map { Self.unspacedLanguages.contains($0.identifier) } ?? false
    separator = isUnspaced ? "" : " "
  }

  var text: String {
    utterances.map(\.text).joined(separator: separator)
  }

  /// A result without timing, where `end` is zero, can only be placed as the
  /// whole transcript, and an empty one says nothing about any audio.
  mutating func add(_ text: String, from start: TimeInterval, to end: TimeInterval) {
    if text.isEmpty && end <= 0 {
      return
    }
    let utterance = Utterance(start: start, end: end, text: text)
    if end <= 0 {
      utterances.removeAll()
    } else {
      utterances.removeAll { $0.isSameAudio(as: utterance) }
    }
    if !text.isEmpty {
      utterances.append(utterance)
      utterances.sort { $0.start < $1.start }
    }
  }
}
