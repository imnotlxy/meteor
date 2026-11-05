import Foundation

/// Apple documents a one-minute limit on recognizing a recording and does not
/// exempt on-device recognition, and neither where a request ran nor whether
/// it stopped early can be observed. So any recording past the limit may have
/// been cut short.
enum SpeechRecognitionLimit {
  static let duration: TimeInterval = 60

  /// `measured` runs only when `reported` is missing or zero, which senders
  /// may leave it as. It is the fallback because AVAudioFile cannot open the
  /// Ogg that voice messages use. With neither, nothing is flagged: an unknown
  /// length says nothing about the limit.
  static func mayCutShort(
    reported: TimeInterval?,
    measured: () -> TimeInterval?
  ) -> Bool {
    let usableReport = reported.flatMap { $0 > 0 ? $0 : nil }
    guard let length = usableReport ?? measured() else {
      return false
    }
    return length > duration
  }
}
