import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:meteor/widgets/formatting_text_field.dart';

/// Key handling of the message composer's focus node.
///
/// It runs before any app-wide shortcut, so it decides which keys stay with
/// the composer: the Enter combination chosen in the settings sends while the
/// other one is left to the text field for a new line, formatting shortcuts
/// apply to a selection, and Esc backs out of a reply or edit. While a
/// suggestion list is shown, the arrows, Enter, Tab and Esc drive it instead.
/// Keys it ignores bubble up, which is how Ctrl+K opens the room switcher
/// unless text is selected for a link.
///
/// In an empty composer ↑ edits the user's last message.
class ComposerKeyHandler {
  final FormattingTextEditingController controller;
  final VoidCallback onSend;
  final ValueChanged<FormatAction> onFormatAction;

  /// Backs out of a reply or edit; false when there was nothing to cancel.
  final bool Function() onCancel;

  /// Reads the send shortcut at key time, see [messageEnterActionIn].
  final MessageEnterAction? Function(KeyEvent event) enterAction;

  final ComposerSuggestionKeys? suggestions;

  /// Starts editing the user's last message; false when there is none to
  /// edit or the composer is busy with something else.
  final bool Function()? onEditLastMessage;

  /// Gets the first say on the undo shortcut, for changes the composer made
  /// itself; false leaves it to the text field's history.
  final bool Function()? onUndo;

  const ComposerKeyHandler({
    required this.controller,
    required this.onSend,
    required this.onFormatAction,
    required this.onCancel,
    required this.enterAction,
    this.suggestions,
    this.onEditLastMessage,
    this.onUndo,
  });

  KeyEventResult handle(FocusNode node, KeyEvent event) {
    // The IME has not committed yet: Enter picks a candidate and Esc drops
    // the composition, so neither the composer nor any shortcut may act.
    if (controller.value.isImeComposing) {
      return KeyEventResult.skipRemainingHandlers;
    }
    if (suggestions?.swallowHeldKey(event) case final result?) {
      return result;
    }
    if (event is KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    if (suggestions case final suggestions? when suggestions.isShown()) {
      if (suggestions.handle(event) case final result?) {
        return result;
      }
    }
    if (enterAction(event) == MessageEnterAction.send) {
      // A held send key repeats; consuming the repeats keeps them from
      // reaching the field as line breaks when the first press could not send.
      if (event is KeyDownEvent) {
        onSend();
      }
      return KeyEventResult.handled;
    }
    if (event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }

    if (event.logicalKey == LogicalKeyboardKey.escape) {
      return onCancel() ? KeyEventResult.handled : KeyEventResult.ignored;
    }

    if (event.logicalKey == LogicalKeyboardKey.arrowUp &&
        controller.text.isEmpty &&
        !_hasModifier() &&
        (onEditLastMessage?.call() ?? false)) {
      return KeyEventResult.handled;
    }

    if (_isUndo(event) && (onUndo?.call() ?? false)) {
      return KeyEventResult.handled;
    }

    final formatAction = formatActionForKeyEvent(event);
    if (formatAction != null) {
      if (!controller.hasFormattableSelection) {
        return KeyEventResult.ignored;
      }
      onFormatAction(formatAction);
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  /// The undo shortcut of the text field, see [DefaultTextEditingShortcuts].
  static bool _isUndo(KeyEvent event) {
    final isApple = switch (defaultTargetPlatform) {
      TargetPlatform.iOS || TargetPlatform.macOS => true,
      _ => false,
    };
    return SingleActivator(
      LogicalKeyboardKey.keyZ,
      control: !isApple,
      meta: isApple,
    ).accepts(event, HardwareKeyboard.instance);
  }
}

bool _hasModifier() {
  final keyboard = HardwareKeyboard.instance;
  return keyboard.isShiftPressed ||
      keyboard.isControlPressed ||
      keyboard.isAltPressed ||
      keyboard.isMetaPressed;
}

/// Keyboard control of a suggestion list shown above the composer, such as
/// the @mention candidates or the emoji of a `:shortcode`.
class ComposerSuggestionKeys {
  final bool Function() isShown;

  /// Moves the highlight by one item; +1 is down.
  final ValueChanged<int> onMoveHighlight;
  final VoidCallback onPickHighlighted;
  final VoidCallback onDismiss;

  ComposerSuggestionKeys({
    required this.isShown,
    required this.onMoveHighlight,
    required this.onPickHighlighted,
    required this.onDismiss,
  });

  /// The key that picked or dismissed, while it is still held. The list is
  /// gone by its first repeat, which would otherwise reach the composer as a
  /// focus change or line break.
  PhysicalKeyboardKey? _actingKey;

  /// Handles the repeats of [_actingKey] until its release; null for any
  /// other event.
  KeyEventResult? swallowHeldKey(KeyEvent event) {
    if (event.physicalKey != _actingKey) {
      return null;
    }
    if (event is KeyRepeatEvent) {
      return KeyEventResult.handled;
    }
    _actingKey = null;
    return null;
  }

  /// Returns null for keys the list leaves to the composer.
  KeyEventResult? handle(KeyEvent event) {
    final hasModifier = _hasModifier();
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowDown || LogicalKeyboardKey.arrowUp
          when !hasModifier:
        onMoveHighlight(
          event.logicalKey == LogicalKeyboardKey.arrowDown ? 1 : -1,
        );
        return KeyEventResult.handled;
      // Every Enter picks, so that none of them sends the half-typed mention
      // as plain text whichever send shortcut is chosen.
      case LogicalKeyboardKey.enter || LogicalKeyboardKey.numpadEnter:
      case LogicalKeyboardKey.tab when !hasModifier:
        if (event is KeyDownEvent) {
          _actingKey = event.physicalKey;
          onPickHighlighted();
        }
        return KeyEventResult.handled;
      case LogicalKeyboardKey.escape:
        if (event is KeyDownEvent) {
          _actingKey = event.physicalKey;
          onDismiss();
        }
        return KeyEventResult.handled;
    }
    return null;
  }
}
