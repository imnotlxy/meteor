import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/emoji_picker.dart';
import 'package:meteor/services/emoji_preferences.dart';

/// Turns reacting by tapping a message twice on and off, and while it is on
/// leads to the picker for the emoji it reacts with.
class DoubleTapReactionSetting extends StatelessWidget {
  const DoubleTapReactionSetting({super.key, required this.onSave});

  /// Runs a change of the settings, as the page saves all of them.
  final void Function(Future<void> Function() save) onSave;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final settings = AppSettingsScope.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SwitchListTile(
          secondary: const Icon(Icons.touch_app_outlined),
          title: Text(l10n.settingsDoubleTapReaction),
          subtitle: Text(l10n.settingsDoubleTapReactionDescription),
          value: settings.doubleTapReactionEnabled,
          onChanged: (enabled) =>
              onSave(() => settings.setDoubleTapReactionEnabled(enabled)),
        ),
        if (settings.doubleTapReactionEnabled)
          ListTile(
            leading: const Icon(Icons.add_reaction_outlined),
            title: Text(l10n.settingsDoubleTapReactionEmoji),
            trailing: EmojiGlyph(settings.doubleTapReactionEmoji, size: 24),
            onTap: () => _pickEmoji(context, settings),
          ),
      ],
    );
  }

  Future<void> _pickEmoji(
    BuildContext context,
    AppSettingsController settings,
  ) async {
    final emoji = await showDialog<String>(
      context: context,
      builder: (dialogContext) => Dialog(
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420, maxHeight: 460),
          child: EmojiPicker(
            customEmoji: settings.customEmoji,
            recentEmoji: EmojiPreferences.instance.recentEmoji,
            skinTone: settings.emojiSkinTone,
            onSelected: (emoji) => Navigator.of(dialogContext).pop(emoji),
          ),
        ),
      ),
    );
    if (emoji != null) {
      onSave(() => settings.setDoubleTapReactionEmoji(emoji));
    }
  }
}
