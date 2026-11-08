/// Slash commands typed at the very start of a message, such as `/me waves`
/// or `/shrug`, and what the message they stand for goes out as.
///
/// The rule: a message whose trimmed text starts with `/name`, followed by
/// whitespace or nothing, where `name` is one of [SlashCommand], is that
/// command. `//text` sends a literal `/text`. Anything else that starts with
/// a slash, an unknown `/foo` or a command that needs text but has none,
/// is sent as typed.
library;

import 'package:meta/meta.dart';

import 'formatted_text.dart';
import 'message_composer.dart';
import 'message_html.dart';

/// The commands the composer understands, in the order the list shows them.
enum SlashCommand {
  /// Sends the rest as an `m.emote`.
  me,

  /// Prepends [shrugEmoticon] to the rest, which may be empty.
  shrug(needsText: false),

  /// Sends the rest hidden as a spoiler.
  spoiler,

  /// Sends the rest with Markdown, whatever the setting says.
  md,

  /// Sends the rest without Markdown, whatever the setting says.
  plain;

  const SlashCommand({this.needsText = true});

  /// Whether the command is sent as typed when nothing follows it.
  final bool needsText;

  /// What the command is typed as, with its slash.
  String get trigger => '/$name';
}

const String shrugEmoticon = r'¯\_(ツ)_/¯';

final RegExp _queryPattern = RegExp(r'^[A-Za-z]*$');
final RegExp _wordEnd = RegExp(r'\s');

/// The command name being typed right before [cursor], or null when no
/// command list should show: the slash must be the first character of
/// [text], and only letters may sit between it and the cursor, which must
/// be at the end of that word.
String? slashCommandQueryAt(String text, int cursor) {
  if (cursor < 1 || cursor > text.length || !text.startsWith('/')) {
    return null;
  }
  final query = text.substring(1, cursor);
  if (!_queryPattern.hasMatch(query)) {
    return null;
  }
  if (cursor < text.length && !_wordEnd.hasMatch(text[cursor])) {
    return null;
  }
  return query;
}

/// The commands whose name starts with [query], ignoring case.
List<SlashCommand> slashCommandSuggestions(String query) {
  final normalized = query.toLowerCase();
  return [
    for (final command in SlashCommand.values)
      if (command.name.startsWith(normalized)) command,
  ];
}

/// What a message typed in the composer goes out as once its command, if
/// any, is applied.
@immutable
class SlashCommandMessage {
  const SlashCommandMessage(this.text, {this.command, this.markdown});

  /// The text to compose, without the command.
  final FormattedText text;

  /// The command applied, or null for a message sent as typed (apart from a
  /// `//` escape).
  final SlashCommand? command;

  /// Whether Markdown is forced on or off for this message; null keeps the
  /// setting.
  final bool? markdown;

  bool get isEmote => command == SlashCommand.me;
}

final RegExp _commandPattern = RegExp(r'^/([a-z]+)(?=\s|$)');

/// Applies the command at the start of [input], if any.
SlashCommandMessage parseSlashCommand(FormattedText input) {
  final trimmed = input.trimmed();
  final text = trimmed.text;
  if (text.startsWith('//')) {
    return SlashCommandMessage(trimmed.replaceRange(0, 1, ''));
  }
  final match = _commandPattern.firstMatch(text);
  final command = SlashCommand.values
      .where((command) => command.name == match?.group(1))
      .firstOrNull;
  if (match == null || command == null) {
    return SlashCommandMessage(input);
  }
  final rest = trimmed.replaceRange(0, match.end, '').trimmed();
  if (rest.text.isEmpty && command.needsText) {
    return SlashCommandMessage(input);
  }
  return switch (command) {
    SlashCommand.me ||
    SlashCommand.shrug => SlashCommandMessage(rest, command: command),
    SlashCommand.spoiler => SlashCommandMessage(
      FormattedText(rest.text, [
        ...rest.spans,
        FormatSpan(TextFormat.spoiler, 0, rest.text.length),
      ]),
      command: command,
    ),
    SlashCommand.md => SlashCommandMessage(
      rest,
      command: command,
      markdown: true,
    ),
    SlashCommand.plain => SlashCommandMessage(
      rest,
      command: command,
      markdown: false,
    ),
  };
}

final RegExp _leadingBlock = RegExp(r'^<(blockquote|pre|ul|ol|h[1-6]|hr)\b');

/// Finishes [composed], the composed text of [message], the way its command
/// asks for: `/shrug` puts [shrugEmoticon] in front, taken literally rather
/// than as Markdown.
ComposedMessage applySlashCommand(
  SlashCommandMessage message,
  ComposedMessage composed,
) {
  if (message.command != SlashCommand.shrug) {
    return composed;
  }
  if (composed.body.isEmpty) {
    return ComposedMessage(
      body: shrugEmoticon,
      formattedBody: null,
      mentionUserIds: composed.mentionUserIds,
      mentionsRoom: composed.mentionsRoom,
    );
  }
  final html = composed.formattedBody;
  final shrugHtml = escapeHtml(shrugEmoticon);
  final startsWithBlock = html != null && _leadingBlock.hasMatch(html);
  return ComposedMessage(
    body: '$shrugEmoticon${startsWithBlock ? '\n' : ' '}${composed.body}',
    formattedBody: switch (html) {
      null => null,
      _ when html.startsWith('<p>') => '<p>$shrugHtml ${html.substring(3)}',
      _ when startsWithBlock => '<p>$shrugHtml</p>$html',
      _ => '$shrugHtml $html',
    },
    mentionUserIds: composed.mentionUserIds,
    mentionsRoom: composed.mentionsRoom,
  );
}
