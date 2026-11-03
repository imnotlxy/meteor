/// The quotes a reply can start with in the composer: the part of a message
/// the user selected, or a message of another room that is answered in a
/// direct chat, where no reply relation can point to it.
library;

import 'package:meteor/services/formatting/formatted_text.dart';

/// [quoted] as a quote block, then a line to write on, in front of [rest].
/// The quote is literal: Markdown characters in it stay as they are, while
/// what is written after it may still use Markdown.
FormattedText quoteInFront(FormattedText quoted, [FormattedText? rest]) {
  final block = _asQuote(quoted.trimmed());
  if (block.text.isEmpty) {
    return rest ?? FormattedText.empty;
  }
  return _join(block, '\n', rest ?? FormattedText.empty);
}

/// The quote a private reply starts with: [header], linked to the quoted
/// message at [permalink], above that message's [content].
FormattedText privateReplyQuote({
  required String header,
  required String permalink,
  required FormattedText content,
}) {
  final linkedHeader = FormattedText(header, [
    FormatSpan(TextFormat.link, 0, header.length, url: permalink),
  ]);
  final body = content.trimmed();
  return quoteInFront(
    body.text.isEmpty ? linkedHeader : _join(linkedHeader, '\n', body),
  );
}

FormattedText _asQuote(FormattedText text) => FormattedText(text.text, [
  ...text.spans,
  FormatSpan(TextFormat.quote, 0, text.text.length, isLiteral: true),
]);

FormattedText _join(
  FormattedText first,
  String separator,
  FormattedText second,
) {
  final offset = first.text.length + separator.length;
  return FormattedText('${first.text}$separator${second.text}', [
    ...first.spans,
    for (final span in second.spans)
      span.copyWith(start: span.start + offset, end: span.end + offset),
  ]);
}
