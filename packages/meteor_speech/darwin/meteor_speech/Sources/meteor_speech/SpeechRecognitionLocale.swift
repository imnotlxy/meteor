import Foundation

/// Picks the recognizer locale for a language tag. `SFSpeechRecognizer` cannot
/// do this itself: given a bare "en" it settles on an arbitrary region.
enum SpeechRecognitionLocale {
  private static let defaultRegions = ["en": "US", "zh": "CN"]

  /// The entry of `supported` closest to `tag`, or nil when none speaks its
  /// language.
  static func resolve(_ tag: String, among supported: [String]) -> String? {
    let requested = Locale(identifier: tag)
    guard let language = requested.language.languageCode?.identifier else {
      return nil
    }
    let candidates = supported
      .filter { Locale(identifier: $0).language.languageCode?.identifier == language }
      .sorted()
    func inRegion(_ region: String?) -> String? {
      candidates.first { Locale(identifier: $0).region?.identifier == region }
    }
    return inRegion(region(of: requested))
      ?? inRegion(defaultRegions[language] ?? language.uppercased())
      ?? candidates.first
  }

  /// Chinese recognizers are told apart by region, while a language tag may
  /// only name the script.
  private static func region(of locale: Locale) -> String? {
    guard locale.language.languageCode?.identifier == "zh" else {
      return locale.region?.identifier
    }
    // Only a script the tag names: `language.script` would also infer one
    // from the region, and take Macau for Taiwan.
    switch Locale.Components(locale: locale).languageComponents.script?.identifier {
    case "Hans":
      return "CN"
    case "Hant":
      return locale.region?.identifier == "HK" ? "HK" : "TW"
    default:
      return locale.region?.identifier
    }
  }
}
