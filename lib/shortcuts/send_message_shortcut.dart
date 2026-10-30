import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';

/// Which Enter combination sends a message; the other one starts a new line.
///
/// Only desktop offers the choice. Phones stay with [enter]: their soft
/// keyboards insert line breaks through the text input and never reach this,
/// so it only applies to a hardware keyboard attached to them.
enum SendMessageShortcut {
  /// Enter sends, Shift+Enter starts a new line; Ctrl+Enter sends as well.
  enter('enter'),

  /// Ctrl+Enter (⌘+Enter on Apple platforms) sends, Enter starts a new line;
  /// Shift+Enter starts a new line as well.
  primaryModifierEnter('primaryModifierEnter');

  const SendMessageShortcut(this.id);

  /// The value persisted in the settings file.
  final String id;

  static SendMessageShortcut byId(Object? id) {
    for (final shortcut in values) {
      if (shortcut.id == id) {
        return shortcut;
      }
    }
    return enter;
  }

  /// The choice in effect on [platform].
  SendMessageShortcut on(TargetPlatform platform) =>
      isDesktopPlatform(platform) ? this : enter;

  /// Labels of the keys that send and of those that start a new line, styled
  /// like the other shortcuts on [platform].
  ({String send, String newLine}) keyLabels(TargetPlatform platform) =>
      switch (on(platform)) {
        enter => (
          send: 'Enter',
          newLine: shiftShortcutLabel('Enter', platform),
        ),
        primaryModifierEnter => (
          send: primaryShortcutLabel('Enter', platform),
          newLine: 'Enter',
        ),
      };
}

/// What an Enter key press does in a message field.
enum MessageEnterAction { send, newLine }

/// Classifies [event] under [shortcut]; `null` when it is not an Enter key.
///
/// A new line is left to the text field rather than inserted here, so the
/// platform text input keeps doing it the way it does in any other field.
MessageEnterAction? messageEnterAction(
  KeyEvent event,
  SendMessageShortcut shortcut,
  TargetPlatform platform,
) {
  if (event.logicalKey != LogicalKeyboardKey.enter &&
      event.logicalKey != LogicalKeyboardKey.numpadEnter) {
    return null;
  }
  final modifiers = _pressedModifiers();
  final primary = usesCommandKey(platform) ? _Modifier.meta : _Modifier.control;
  // Only the exact combinations send, so Alt, AltGr or a second modifier held
  // by accident never sends a half-written message.
  final sends = switch (shortcut.on(platform)) {
    SendMessageShortcut.enter =>
      modifiers.isEmpty ||
          (modifiers.length == 1 && modifiers.contains(primary)),
    SendMessageShortcut.primaryModifierEnter =>
      modifiers.length == 1 && modifiers.contains(primary),
  };
  return sends ? MessageEnterAction.send : MessageEnterAction.newLine;
}

/// Like [messageEnterAction], under the settings and platform of [context].
/// Meant for key handlers, so a changed setting applies to open fields too.
MessageEnterAction? messageEnterActionIn(BuildContext context, KeyEvent event) {
  final shortcut =
      AppSettingsScope.maybeRead(context)?.sendMessageShortcut ??
      SendMessageShortcut.enter;
  return messageEnterAction(event, shortcut, Theme.of(context).platform);
}

enum _Modifier { shift, control, alt, meta }

Set<_Modifier> _pressedModifiers() {
  final keyboard = HardwareKeyboard.instance;
  return {
    if (keyboard.isShiftPressed) _Modifier.shift,
    if (keyboard.isControlPressed) _Modifier.control,
    if (keyboard.isAltPressed ||
        keyboard.logicalKeysPressed.contains(LogicalKeyboardKey.altGraph))
      _Modifier.alt,
    if (keyboard.isMetaPressed) _Modifier.meta,
  };
}
