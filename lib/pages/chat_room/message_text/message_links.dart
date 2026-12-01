part of 'message_text.dart';

/// Opens a link of a message the way tapping it in the text does: Matrix
/// links in the app, a user's in their profile when [onMentionTap] is
/// given, web pages in the browser.
void openMessageLink(String url, {ValueChanged<String>? onMentionTap}) {
  switch (MatrixLink.tryParse(url)) {
    case MatrixUserLink(:final userId) when onMentionTap != null:
      onMentionTap(userId);
    case final link?:
      MatrixLinkRouter.instance.open(link);
    case null:
      final webUrl = _messageLinkUrl(url);
      if (webUrl != null) {
        launchUrl(Uri.parse(webUrl), mode: LaunchMode.externalApplication);
      }
  }
}

/// The web page a message with [text] and [formattedText] shows a preview
/// of: the first one it links to in its own words. Links in quotes, code
/// and spoilers are passed over, as the sender did not put them up to be
/// seen at a glance, and so are links into Matrix, which the app opens.
/// [formattedDocument] is the document [formattedText] came with.
String? previewableLinkOf(
  String text,
  String? formattedText, {
  MessageDocumentData? formattedDocument,
}) {
  final document = formattedText == null
      ? null
      : MessageDocumentCache.instance._obtain(formattedText, formattedDocument);
  if (document == null) {
    return _detectPlainTextLinks(text)
        .map((link) => _previewableUrl(link.url))
        .nonNulls
        .firstOrNull;
  }
  for (final block in document.blocks) {
    final markup = block.markup;
    if (markup == null) {
      continue;
    }
    for (final link in markup.linkRanges) {
      if (_isSetApart(markup, link)) {
        continue;
      }
      if (_previewableUrl(link.url) case final url?) {
        return url;
      }
    }
  }
  return null;
}

/// Only pages out on the web are asked about: not with the credentials of
/// whoever sent the link, and not on the homeserver's own machine or the
/// network it is in, which it would otherwise read for the sender. Rust
/// checks the same before it asks.
String? _previewableUrl(String url) {
  final webUrl = _messageLinkUrl(url);
  if (webUrl == null || MatrixLink.tryParse(webUrl) != null) {
    return null;
  }
  final uri = Uri.tryParse(webUrl);
  final scheme = uri?.scheme.toLowerCase();
  if (uri == null || (scheme != 'http' && scheme != 'https')) {
    return null;
  }
  if (uri.userInfo.isNotEmpty || !_isPublicHost(uri.host)) {
    return null;
  }
  return webUrl;
}

/// Whether [host] names a machine out on the web, as far as the address
/// itself tells; a name could still lead anywhere, which the homeserver's
/// own rules for previews have to stop.
bool _isPublicHost(String host) {
  if (host.contains(':')) {
    try {
      return _isPublicIPv6(Uri.parseIPv6Address(host));
    } on FormatException {
      return false;
    }
  }
  final labels = host.toLowerCase().split('.');
  while (labels.length > 1 && labels.last.isEmpty) {
    labels.removeLast();
  }
  final name = labels.join('.');
  if (name.isEmpty || name == 'localhost' || name.endsWith('.localhost')) {
    return false;
  }
  // Browsers, and the URL parser in Rust, read a host that ends in a number
  // as an IPv4 address, such as `127.1` or `0x7f000001`.
  if (!_isNumber(labels.last)) {
    return true;
  }
  final address = _ipv4Of(labels);
  return address != null && _isPublicIPv4(address);
}

bool _isNumber(String label) =>
    RegExp(r'^(\d+|0[xX][0-9a-fA-F]*)$').hasMatch(label);

/// The four bytes of an IPv4 address the way the URL standard reads a host
/// that ends in a number, or null where it is none.
List<int>? _ipv4Of(List<String> labels) {
  if (labels.length > 4) {
    return null;
  }
  final numbers = <int>[];
  for (final label in labels) {
    final int? number;
    if (label.startsWith('0x') || label.startsWith('0X')) {
      number = label.length == 2
          ? 0
          : int.tryParse(label.substring(2), radix: 16);
    } else if (label.length > 1 && label.startsWith('0')) {
      number = int.tryParse(label.substring(1), radix: 8);
    } else {
      number = int.tryParse(label);
    }
    if (number == null || number < 0) {
      return null;
    }
    numbers.add(number);
  }
  final last = numbers.removeLast();
  if (numbers.any((number) => number > 255) ||
      last >= 1 << (8 * (4 - numbers.length))) {
    return null;
  }
  final value = numbers.indexed.fold(
    last,
    (value, part) => value + (part.$2 << (8 * (3 - part.$1))),
  );
  return [for (var shift = 24; shift >= 0; shift -= 8) (value >> shift) & 0xff];
}

bool _isPublicIPv4(List<int> address) {
  final [first, second, ...] = address;
  return !(first == 0 ||
      first == 10 ||
      first == 127 ||
      (first == 100 && second >= 64 && second < 128) ||
      (first == 169 && second == 254) ||
      (first == 172 && second >= 16 && second < 32) ||
      (first == 192 && second == 168) ||
      address.every((byte) => byte == 255));
}

bool _isPublicIPv6(List<int> address) {
  final isMapped =
      address.take(10).every((byte) => byte == 0) &&
      address[10] == 0xff &&
      address[11] == 0xff;
  if (isMapped) {
    return _isPublicIPv4(address.sublist(12));
  }
  final isUnspecifiedOrLoopback =
      address.take(15).every((byte) => byte == 0) && address[15] <= 1;
  final [first, second, ...] = address;
  return !(isUnspecifiedOrLoopback ||
      first & 0xfe == 0xfc ||
      (first == 0xfe && second & 0xc0 >= 0x80));
}

bool _isSetApart(_MessageMarkup markup, _MessageLinkRange link) {
  bool covers(int start, int end) => start <= link.start && link.start < end;
  return markup.quoteRanges.any((range) => covers(range.start, range.end)) ||
      markup.codeBlockRanges.any((range) => covers(range.start, range.end)) ||
      markup.runs.any(
        (run) =>
            covers(run.start, run.end) &&
            (run.code || run.quote || run.spoilerIndex != null),
      );
}
