/// Decoding of HTML character references, shared by everything that reads
/// message HTML so a message shows the same text in its bubble and in the
/// composer when it is edited.
library;

final RegExp _characterReference = RegExp(
  r'&(?:#([xX][0-9a-fA-F]+|[0-9]+)|([A-Za-z][A-Za-z0-9]*));',
);

const String _replacementCharacter = '\ufffd';

const Map<String, String> _namedCharacterReferences = {
  'amp': '&',
  'lt': '<',
  'gt': '>',
  'quot': '"',
  'apos': "'",
  'nbsp': '\u00a0',
  'shy': '\u00ad',
  'ensp': '\u2002',
  'emsp': '\u2003',
  'thinsp': '\u2009',
  'zwnj': '\u200c',
  'zwj': '\u200d',
  'ndash': '–',
  'mdash': '—',
  'lsquo': '‘',
  'rsquo': '’',
  'sbquo': '‚',
  'ldquo': '“',
  'rdquo': '”',
  'bdquo': '„',
  'laquo': '«',
  'raquo': '»',
  'lsaquo': '‹',
  'rsaquo': '›',
  'hellip': '…',
  'bull': '•',
  'middot': '·',
  'prime': '′',
  'Prime': '″',
  'dagger': '†',
  'Dagger': '‡',
  'permil': '‰',
  'sect': '§',
  'para': '¶',
  'copy': '©',
  'reg': '®',
  'trade': '™',
  'deg': '°',
  'plusmn': '±',
  'times': '×',
  'divide': '÷',
  'minus': '−',
  'ne': '≠',
  'le': '≤',
  'ge': '≥',
  'frac12': '½',
  'frac14': '¼',
  'frac34': '¾',
  'micro': 'µ',
  'cent': '¢',
  'pound': '£',
  'yen': '¥',
  'euro': '€',
  'larr': '←',
  'uarr': '↑',
  'rarr': '→',
  'darr': '↓',
  'harr': '↔',
  'iexcl': '¡',
  'iquest': '¿',
};

/// Replaces the character references in [text] in a single pass, so an
/// escaped ampersand such as `&amp;quot;` stays the literal text `&quot;`.
///
/// Numeric references that name no Unicode scalar value become U+FFFD, as
/// in browsers; unknown named references are kept as written.
String decodeHtmlEntities(String text) {
  if (!text.contains('&')) {
    return text;
  }
  return text.replaceAllMapped(_characterReference, (match) {
    final numeric = match.group(1);
    if (numeric == null) {
      return _namedCharacterReferences[match.group(2)] ?? match.group(0)!;
    }
    final isHex = numeric.startsWith('x') || numeric.startsWith('X');
    final codePoint = int.tryParse(
      isHex ? numeric.substring(1) : numeric,
      radix: isHex ? 16 : 10,
    );
    return _isScalarValue(codePoint)
        ? String.fromCharCode(codePoint!)
        : _replacementCharacter;
  });
}

bool _isScalarValue(int? codePoint) =>
    codePoint != null &&
    codePoint > 0 &&
    codePoint <= 0x10FFFF &&
    (codePoint < 0xD800 || codePoint > 0xDFFF);
