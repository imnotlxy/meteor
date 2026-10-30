import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/widgets/formatting_text_field.dart';

/// Key handling of the message composer's focus node.
///
/// It runs before any app-wide shortcut, so it decides which keys stay with
/// the composer: Enter sends, formatting shortcuts apply to a selection, and
/// Esc backs out of a reply or edit. Keys it ignores bubble up, which is how
/// Ctrl+K opens the room switcher unless text is selected for a link.
class ComposerKeyHandler {
  final FormattingTextEditingController controller;
  final VoidCallback onSend;
  final ValueChanged<FormatAction> onFormatAction;

  /// Backs out of a reply or edit; false when there was nothing to cancel.
  final bool Function() onCancel;

  const ComposerKeyHandler({
    required this.controller,
    required this.onSend,
    required this.onFormatAction,
    required this.onCancel,
  });

  KeyEventResult handle(FocusNode node, KeyEvent event) {
    // The IME has not committed yet: Enter picks a candidate and Esc drops
    // the composition, so neither the composer nor any shortcut may act.
    if (controller.value.isImeComposing) {
      return KeyEventResult.skipRemainingHandlers;
    }
    if (event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }

    if (event.logicalKey == LogicalKeyboardKey.escape) {
      return onCancel() ? KeyEventResult.handled : KeyEventResult.ignored;
    }

    final formatAction = formatActionForKeyEvent(event);
    if (formatAction != null) {
      if (!controller.hasFormattableSelection) {
        return KeyEventResult.ignored;
      }
      onFormatAction(formatAction);
      return KeyEventResult.handled;
    }

    if (event.logicalKey != LogicalKeyboardKey.enter &&
        event.logicalKey != LogicalKeyboardKey.numpadEnter) {
      return KeyEventResult.ignored;
    }
    if (HardwareKeyboard.instance.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    onSend();
    return KeyEventResult.handled;
  }
}
