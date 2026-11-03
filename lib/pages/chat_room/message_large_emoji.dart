part of 'chat_room_page.dart';

TextStyle _messageBodyStyleForMessage(
  ChatMessage message,
  TextStyle baseStyle,
) {
  if (!_shouldUseLargeEmojiMessageStyle(message)) {
    return baseStyle;
  }

  final fontSize = baseStyle.fontSize ?? 14;
  return baseStyle.copyWith(fontSize: fontSize * 2.8, height: 1.1);
}

bool _shouldUseLargeEmojiMessageStyle(ChatMessage message) {
  if (message.isSystem ||
      message.hasImage ||
      message.hasAudio ||
      message.hasFile) {
    return false;
  }
  final formattedBody = message.formattedBody;
  final markup = formattedBody == null
      ? null
      : _MessageDocumentCache.instance.obtain(formattedBody).markup;
  if (markup != null && markup.isShortEmoticonOnly) {
    return true;
  }
  return _isShortSingleLineEmojiText(message.body);
}

bool _isShortSingleLineEmojiText(String text) {
  if (text.contains('\n') || text.contains('\r')) {
    return false;
  }
  final emojiCount = _emojiClusterCount(text);
  return emojiCount != null && emojiCount > 0 && emojiCount <= 3;
}

/// Number of emoji in [text], or `null` if it contains anything else.
int? _emojiClusterCount(String text) {
  final runes = text.runes.toList(growable: false);
  var index = 0;
  var emojiCount = 0;
  while (index < runes.length) {
    final nextIndex = _consumeEmojiCluster(runes, index);
    if (nextIndex == index) {
      return null;
    }
    emojiCount++;
    index = nextIndex;
  }
  return emojiCount;
}

int _consumeEmojiCluster(List<int> runes, int start) {
  var index = _consumeEmojiCore(runes, start);
  if (index == start) {
    return start;
  }

  index = _consumeEmojiTrailingCodePoints(runes, index);
  while (index < runes.length && runes[index] == 0x200d) {
    final nextIndex = _consumeEmojiCore(runes, index + 1);
    if (nextIndex == index + 1) {
      return start;
    }
    index = _consumeEmojiTrailingCodePoints(runes, nextIndex);
  }
  return index;
}

int _consumeEmojiCore(List<int> runes, int start) {
  if (start >= runes.length) {
    return start;
  }

  final rune = runes[start];
  final keycapEnd = _consumeKeycapEmoji(runes, start);
  if (keycapEnd != start) {
    return keycapEnd;
  }

  if (_isRegionalIndicator(rune)) {
    final nextIndex = start + 1;
    if (nextIndex < runes.length && _isRegionalIndicator(runes[nextIndex])) {
      return nextIndex + 1;
    }
    return start;
  }

  if (!_isEmojiBaseRune(rune)) {
    return start;
  }
  return start + 1;
}

int _consumeKeycapEmoji(List<int> runes, int start) {
  final rune = runes[start];
  if (!_isKeycapBaseRune(rune)) {
    return start;
  }

  var index = start + 1;
  if (index < runes.length && _isVariationSelector(runes[index])) {
    index++;
  }
  if (index < runes.length && runes[index] == 0x20e3) {
    return index + 1;
  }
  return start;
}

int _consumeEmojiTrailingCodePoints(List<int> runes, int start) {
  var index = start;
  while (index < runes.length && _isVariationSelector(runes[index])) {
    index++;
  }
  if (index < runes.length && _isEmojiModifier(runes[index])) {
    index++;
  }
  if (index < runes.length && _isEmojiTagRune(runes[index])) {
    while (index < runes.length && _isEmojiTagRune(runes[index])) {
      index++;
    }
  }
  return index;
}

bool _isKeycapBaseRune(int rune) {
  return rune == 0x23 || rune == 0x2a || (rune >= 0x30 && rune <= 0x39);
}

bool _isRegionalIndicator(int rune) {
  return rune >= 0x1f1e6 && rune <= 0x1f1ff;
}

bool _isVariationSelector(int rune) {
  return rune == 0xfe0e || rune == 0xfe0f;
}

bool _isEmojiModifier(int rune) {
  return rune >= 0x1f3fb && rune <= 0x1f3ff;
}

bool _isEmojiTagRune(int rune) {
  return rune >= 0xe0020 && rune <= 0xe007f;
}

bool _isEmojiBaseRune(int rune) {
  return rune == 0x00a9 ||
      rune == 0x00ae ||
      rune == 0x203c ||
      rune == 0x2049 ||
      rune == 0x2122 ||
      rune == 0x2139 ||
      (rune >= 0x2194 && rune <= 0x2199) ||
      (rune >= 0x21a9 && rune <= 0x21aa) ||
      (rune >= 0x231a && rune <= 0x231b) ||
      rune == 0x2328 ||
      rune == 0x23cf ||
      (rune >= 0x23e9 && rune <= 0x23f3) ||
      (rune >= 0x23f8 && rune <= 0x23fa) ||
      rune == 0x24c2 ||
      (rune >= 0x25aa && rune <= 0x25ab) ||
      rune == 0x25b6 ||
      rune == 0x25c0 ||
      (rune >= 0x25fb && rune <= 0x25fe) ||
      (rune >= 0x2600 && rune <= 0x27bf) ||
      (rune >= 0x2934 && rune <= 0x2935) ||
      (rune >= 0x2b05 && rune <= 0x2b07) ||
      (rune >= 0x2b1b && rune <= 0x2b1c) ||
      rune == 0x2b50 ||
      rune == 0x2b55 ||
      rune == 0x3030 ||
      rune == 0x303d ||
      rune == 0x3297 ||
      rune == 0x3299 ||
      (rune >= 0x1f000 && rune <= 0x1faff);
}
