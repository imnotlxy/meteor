import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/call/call_scope.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:meteor/widgets/formatting_text_field.dart';

/// Lists every keyboard shortcut of the desktop app, grouped by where it
/// applies.
Future<void> showShortcutsHelpDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (context) => const _ShortcutsHelpDialog(),
  );
}

class _ShortcutEntry {
  final String keys;
  final String description;

  const _ShortcutEntry(this.keys, this.description);
}

class _ShortcutsHelpDialog extends StatelessWidget {
  const _ShortcutsHelpDialog();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final platform = Theme.of(context).platform;
    final messageKeys =
        (AppSettingsScope.maybeOf(context)?.sendMessageShortcut ??
                SendMessageShortcut.enter)
            .keyLabels(platform);
    final sections = <(String, String?, List<_ShortcutEntry>)>[
      (
        l10n.shortcutsNavigationSection,
        null,
        [
          _ShortcutEntry(
            primaryShortcutLabel('K', platform),
            l10n.shortcutsOpenRoomSwitcher,
          ),
          _ShortcutEntry(
            primaryShortcutLabel('N', platform),
            l10n.roomListNewChat,
          ),
          _ShortcutEntry(
            primaryShortcutLabel('F', platform),
            l10n.shortcutsSearchRoom,
          ),
          _ShortcutEntry(
            primaryShortcutLabel('F', platform, shift: true),
            l10n.globalSearchTitle,
          ),
          _ShortcutEntry(
            primaryShortcutLabel('G', platform),
            l10n.shortcutsJumpToDate,
          ),
          _ShortcutEntry(
            roomSwitchShortcutLabel('↑ ↓', platform),
            l10n.shortcutsPreviousNextRoom,
          ),
          _ShortcutEntry(
            roomSwitchShortcutLabel('↑ ↓', platform, shift: true),
            l10n.shortcutsPreviousNextUnreadRoom,
          ),
          _ShortcutEntry('Esc', l10n.shortcutsFocusComposer),
          _ShortcutEntry(
            '${primaryShortcutLabel('/', platform)} · ?',
            l10n.shortcutsShowHelp,
          ),
        ],
      ),
      (
        l10n.shortcutsRoomSwitcherSection,
        null,
        [
          _ShortcutEntry('↑ ↓', l10n.shortcutsMoveSelection),
          _ShortcutEntry('Enter', l10n.shortcutsOpenSelection),
          _ShortcutEntry('Esc', l10n.shortcutsClose),
        ],
      ),
      (
        l10n.shortcutsComposerSection,
        null,
        [
          _ShortcutEntry(messageKeys.send, l10n.shortcutsSend),
          _ShortcutEntry(messageKeys.newLine, l10n.shortcutsNewLine),
          _ShortcutEntry('Esc', l10n.shortcutsCancelReplyOrEdit),
          _ShortcutEntry('↑', l10n.shortcutsEditLastMessage),
          _ShortcutEntry(
            primaryShortcutLabel('↑ ↓', platform),
            l10n.shortcutsReplyToAdjacentMessage,
          ),
        ],
      ),
      (
        l10n.shortcutsSelectionSection,
        null,
        [
          _ShortcutEntry(
            shiftShortcutLabel(l10n.shortcutsClick, platform),
            l10n.shortcutsSelectUpToClicked,
          ),
          _ShortcutEntry(
            shiftShortcutLabel('↑ ↓', platform),
            l10n.shortcutsExtendSelection,
          ),
        ],
      ),
      (
        l10n.shortcutsFormattingSection,
        l10n.shortcutsFormattingNote,
        [
          for (final action in FormatAction.values)
            _ShortcutEntry(action.shortcutLabel(platform), action.label(l10n)),
        ],
      ),
      if (CallScope.maybeOf(context)?.offersCalls ?? false)
        (
          l10n.shortcutsCallsSection,
          null,
          [
            _ShortcutEntry(
              primaryShortcutLabel('A', platform, shift: true),
              l10n.shortcutsAnswerCall,
            ),
            _ShortcutEntry(
              primaryShortcutLabel('D', platform, shift: true),
              l10n.shortcutsDeclineCall,
            ),
            _ShortcutEntry(
              primaryShortcutLabel('D', platform),
              l10n.shortcutsToggleMute,
            ),
            _ShortcutEntry(
              primaryShortcutLabel('E', platform),
              l10n.shortcutsToggleCamera,
            ),
          ],
        ),
      (
        l10n.shortcutsImageViewerSection,
        null,
        [
          _ShortcutEntry('← →', l10n.shortcutsPreviousNextImage),
          _ShortcutEntry('Esc', l10n.shortcutsClose),
        ],
      ),
    ];

    return AlertDialog(
      title: Text(l10n.shortcutsTitle),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final (title, note, entries) in sections)
                _ShortcutSection(title: title, note: note, entries: entries),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.shortcutsDone),
        ),
      ],
    );
  }
}

class _ShortcutSection extends StatelessWidget {
  final String title;
  final String? note;
  final List<_ShortcutEntry> entries;

  const _ShortcutSection({
    required this.title,
    required this.note,
    required this.entries,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            title,
            style: textTheme.titleSmall?.copyWith(color: colorScheme.primary),
          ),
          if (note case final note?)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                note,
                style: textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          const SizedBox(height: 4),
          for (final entry in entries) _ShortcutRow(entry: entry),
        ],
      ),
    );
  }
}

class _ShortcutRow extends StatelessWidget {
  final _ShortcutEntry entry;

  const _ShortcutRow({required this.entry});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(child: Text(entry.description, style: textTheme.bodyMedium)),
          const SizedBox(width: 16),
          DecoratedBox(
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              child: Text(
                entry.keys,
                style: textTheme.labelMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
