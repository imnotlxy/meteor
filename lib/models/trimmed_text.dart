/// Optional free-text input, where whitespace alone means "nothing entered".
extension TrimmedOrNull on String {
  /// This text without surrounding whitespace, or `null` when nothing is left.
  String? get trimmedOrNull {
    final trimmed = trim();
    return trimmed.isEmpty ? null : trimmed;
  }
}
