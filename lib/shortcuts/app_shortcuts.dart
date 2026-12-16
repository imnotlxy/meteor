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
  TargetPlatform.linux => true,
  _ => false,
};

/// A shortcut with the primary modifier, Ctrl.
SingleActivator primaryShortcut(LogicalKeyboardKey key, {bool shift = false}) =>
    SingleActivator(key, control: true, shift: shift);

/// Formats a primary-modifier shortcut the way the formatting toolbar does.
String primaryShortcutLabel(String key, {bool shift = false}) =>
    'Ctrl+${shift ? 'Shift+' : ''}$key';

String shiftShortcutLabel(String key) => 'Shift+$key';

/// Alt with an arrow switches rooms, as in other chat apps.
SingleActivator roomSwitchShortcut(
  LogicalKeyboardKey key, {
  bool shift = false,
}) => SingleActivator(key, alt: true, shift: shift);

String roomSwitchShortcutLabel(String key, {bool shift = false}) =>
    'Alt+${shift ? 'Shift+' : ''}$key';

Map<ShortcutActivator, Intent> appShortcutBindings() {
  return {
    primaryShortcut(LogicalKeyboardKey.keyK): const OpenRoomSwitcherIntent(),
    primaryShortcut(LogicalKeyboardKey.keyF): const SearchRoomMessagesIntent(),
    primaryShortcut(LogicalKeyboardKey.keyF, shift: true):
        const SearchAllMessagesIntent(),
    primaryShortcut(LogicalKeyboardKey.keyN): const NewChatIntent(),
    primaryShortcut(LogicalKeyboardKey.slash): const ShowShortcutsHelpIntent(),
    const CharacterActivator('?'): const ShowShortcutsHelpIntent(),
    const SingleActivator(LogicalKeyboardKey.escape):
        const FocusComposerIntent(),
    primaryShortcut(LogicalKeyboardKey.keyG): const JumpToDateIntent(),
    primaryShortcut(LogicalKeyboardKey.arrowUp):
        const ReplyToAdjacentMessageIntent(older: true),
    primaryShortcut(LogicalKeyboardKey.arrowDown):
        const ReplyToAdjacentMessageIntent(older: false),
    roomSwitchShortcut(LogicalKeyboardKey.arrowUp): const SwitchRoomIntent(
      forward: false,
    ),
    roomSwitchShortcut(LogicalKeyboardKey.arrowDown): const SwitchRoomIntent(
      forward: true,
    ),
    roomSwitchShortcut(LogicalKeyboardKey.arrowUp, shift: true):
        const SwitchRoomIntent(forward: false, unreadOnly: true),
    roomSwitchShortcut(LogicalKeyboardKey.arrowDown, shift: true):
        const SwitchRoomIntent(forward: true, unreadOnly: true),
  };
}

/// Installs [appShortcutBindings] on desktop platforms.
class AppShortcuts extends StatelessWidget {
  final Widget child;

  const AppShortcuts({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    if (!isDesktopPlatform(Theme.of(context).platform)) {
      return child;
    }
    return Shortcuts(shortcuts: appShortcutBindings(), child: child);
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
