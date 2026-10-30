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

class FocusComposerIntent extends Intent {
  const FocusComposerIntent();
}

class ShowShortcutsHelpIntent extends Intent {
  const ShowShortcutsHelpIntent();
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

Map<ShortcutActivator, Intent> appShortcutBindings(TargetPlatform platform) {
  return {
    primaryShortcut(LogicalKeyboardKey.keyK, platform):
        const OpenRoomSwitcherIntent(),
    primaryShortcut(LogicalKeyboardKey.keyF, platform):
        const SearchRoomMessagesIntent(),
    primaryShortcut(LogicalKeyboardKey.slash, platform):
        const ShowShortcutsHelpIntent(),
    const CharacterActivator('?'): const ShowShortcutsHelpIntent(),
    const SingleActivator(LogicalKeyboardKey.escape):
        const FocusComposerIntent(),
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
  final VoidCallback onInvoke;
  final bool Function()? enabledWhen;

  AppShortcutAction({required this.onInvoke, this.enabledWhen});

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
    onInvoke();
    return null;
  }
}

bool _isPlainCharacterEvent() {
  final keyboard = HardwareKeyboard.instance;
  return !keyboard.isControlPressed &&
      !keyboard.isMetaPressed &&
      !keyboard.isAltPressed;
}
