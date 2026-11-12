import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Desktop-wide navigation shortcuts.
///
/// [AppShortcuts] binds keys to intents near the root of the app, while the
/// pages that can fulfil an intent (the room list, a chat room) provide the
/// matching actions. Because actions are looked up from the focused widget,
/// a dialog, image viewer or search page pushed on top never resolves them:
/// those routes are not descendants of the pages, so the keys fall through to
/// their own handlers instead of triggering anything behind them.
class OpenRoomSwitcherIntent extends Intent {
  const OpenRoomSwitcherIntent();
}

class SearchRoomMessagesIntent extends Intent {
  const SearchRoomMessagesIntent();
}

/// Opens the search of the messages of all rooms.
class SearchAllMessagesIntent extends Intent {
  const SearchAllMessagesIntent();
}

/// Opens the ways to start a new chat.
class NewChatIntent extends Intent {
  const NewChatIntent();
}

class FocusComposerIntent extends Intent {
  const FocusComposerIntent();
}

class ShowShortcutsHelpIntent extends Intent {
  const ShowShortcutsHelpIntent();
}

/// Replies to the message above or below the one replied to in the open
/// timeline.
class ReplyToAdjacentMessageIntent extends Intent {
  final bool older;

  const ReplyToAdjacentMessageIntent({required this.older});
}

/// Opens a date picker and shows the open room's history from that day on.
class JumpToDateIntent extends Intent {
  const JumpToDateIntent();
}

/// Opens the room above or below the open one in the room list, or the
/// nearest one with unread messages in that direction.
class SwitchRoomIntent extends Intent {
  final bool forward;
  final bool unreadOnly;

  const SwitchRoomIntent({required this.forward, this.unreadOnly = false});
}

bool isDesktopPlatform(TargetPlatform platform) => switch (platform) {
  TargetPlatform.linux ||
  TargetPlatform.macOS ||
  TargetPlatform.windows => true,
  TargetPlatform.android ||
  TargetPlatform.fuchsia ||
  TargetPlatform.iOS => false,
};

/// Whether the platform's primary modifier is Cmd rather than Ctrl.
bool usesCommandKey(TargetPlatform platform) =>
    platform == TargetPlatform.macOS || platform == TargetPlatform.iOS;

/// The platform's primary modifier: Cmd on Apple platforms, Ctrl elsewhere.
SingleActivator primaryShortcut(
  LogicalKeyboardKey key,
  TargetPlatform platform, {
  bool shift = false,
}) {
  final useCommand = usesCommandKey(platform);
  return SingleActivator(
    key,
    control: !useCommand,
    meta: useCommand,
    shift: shift,
  );
}

/// Formats a primary-modifier shortcut the way the formatting toolbar does.
String primaryShortcutLabel(
  String key,
  TargetPlatform platform, {
  bool shift = false,
}) {
  final useCommand = usesCommandKey(platform);
  final primary = useCommand ? '⌘' : 'Ctrl+';
  final shiftLabel = shift ? (useCommand ? '⇧' : 'Shift+') : '';
  return '$primary$shiftLabel$key';
}

String shiftShortcutLabel(String key, TargetPlatform platform) =>
    usesCommandKey(platform) ? '⇧$key' : 'Shift+$key';

/// Alt with an arrow switches rooms, as in other chat apps. On Apple
/// platforms Option+arrow moves the caret by paragraph and Ctrl+arrow belongs
/// to Mission Control, so it is ⌥⌘ there, which is how browsers switch tabs.
SingleActivator roomSwitchShortcut(
  LogicalKeyboardKey key,
  TargetPlatform platform, {
  bool shift = false,
}) => SingleActivator(
  key,
  alt: true,
  meta: usesCommandKey(platform),
  shift: shift,
);

String roomSwitchShortcutLabel(
  String key,
  TargetPlatform platform, {
  bool shift = false,
}) {
  if (usesCommandKey(platform)) {
    return '⌥${shift ? '⇧' : ''}⌘$key';
  }
  return 'Alt+${shift ? 'Shift+' : ''}$key';
}

Map<ShortcutActivator, Intent> appShortcutBindings(TargetPlatform platform) {
  return {
    primaryShortcut(LogicalKeyboardKey.keyK, platform):
        const OpenRoomSwitcherIntent(),
    primaryShortcut(LogicalKeyboardKey.keyF, platform):
        const SearchRoomMessagesIntent(),
    primaryShortcut(LogicalKeyboardKey.keyF, platform, shift: true):
        const SearchAllMessagesIntent(),
    primaryShortcut(LogicalKeyboardKey.keyN, platform): const NewChatIntent(),
    primaryShortcut(LogicalKeyboardKey.slash, platform):
        const ShowShortcutsHelpIntent(),
    const CharacterActivator('?'): const ShowShortcutsHelpIntent(),
    const SingleActivator(LogicalKeyboardKey.escape):
        const FocusComposerIntent(),
    primaryShortcut(LogicalKeyboardKey.keyG, platform):
        const JumpToDateIntent(),
    primaryShortcut(LogicalKeyboardKey.arrowUp, platform):
        const ReplyToAdjacentMessageIntent(older: true),
    primaryShortcut(LogicalKeyboardKey.arrowDown, platform):
        const ReplyToAdjacentMessageIntent(older: false),
    roomSwitchShortcut(LogicalKeyboardKey.arrowUp, platform):
        const SwitchRoomIntent(forward: false),
    roomSwitchShortcut(LogicalKeyboardKey.arrowDown, platform):
        const SwitchRoomIntent(forward: true),
    roomSwitchShortcut(LogicalKeyboardKey.arrowUp, platform, shift: true):
        const SwitchRoomIntent(forward: false, unreadOnly: true),
    roomSwitchShortcut(LogicalKeyboardKey.arrowDown, platform, shift: true):
        const SwitchRoomIntent(forward: true, unreadOnly: true),
  };
}

/// Installs [appShortcutBindings] on desktop platforms.
class AppShortcuts extends StatelessWidget {
  final Widget child;

  const AppShortcuts({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    final platform = Theme.of(context).platform;
    if (!isDesktopPlatform(platform)) {
      return child;
    }
    return Shortcuts(shortcuts: appShortcutBindings(platform), child: child);
  }
}

extension ImeComposing on TextEditingValue {
  /// Whether an input method is still composing text, e.g. a Chinese IME
  /// showing candidates. Keys then belong to the IME: Enter picks a candidate
  /// and must not send or trigger anything.
  bool get isImeComposing => isComposingRangeValid && !composing.isCollapsed;
}

EditableTextState? _focusedEditableText() {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null || !context.mounted) {
    return null;
  }
  return context.findAncestorStateOfType<EditableTextState>();
}

bool isTextInputFocused() => _focusedEditableText() != null;

bool isFocusedTextComposing() =>
    _focusedEditableText()?.textEditingValue.isImeComposing ?? false;

/// An action for an app shortcut that stands back while an IME composes, and
/// lets plain-character shortcuts such as `?` be typed into text fields.
class AppShortcutAction<T extends Intent> extends Action<T> {
  final void Function(T intent) _invoke;
  final bool Function()? enabledWhen;

  AppShortcutAction({required VoidCallback onInvoke, this.enabledWhen})
    : _invoke = ((_) => onInvoke());

  /// For intents that carry what to do, like a direction.
  AppShortcutAction.withIntent({
    required void Function(T intent) onInvoke,
    this.enabledWhen,
  }) : _invoke = onInvoke;

  @override
  bool isEnabled(T intent) {
    if (isFocusedTextComposing()) {
      return false;
    }
    if (intent is ShowShortcutsHelpIntent && _isPlainCharacterEvent()) {
      if (isTextInputFocused()) {
        return false;
      }
    }
    return enabledWhen?.call() ?? true;
  }

  @override
  Object? invoke(T intent) {
    _invoke(intent);
    return null;
  }
}

bool _isPlainCharacterEvent() {
  final keyboard = HardwareKeyboard.instance;
  return !keyboard.isControlPressed &&
      !keyboard.isMetaPressed &&
      !keyboard.isAltPressed;
}
