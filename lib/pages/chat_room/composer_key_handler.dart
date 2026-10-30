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
/// apply to a selection, and Esc backs out of a reply or edit. Keys it ignores bubble up, which is how
/// Ctrl+K opens the room switcher unless text is selected for a link.
class ComposerKeyHandler {
  final FormattingTextEditingController controller;
  final VoidCallback onSend;
  final ValueChanged<FormatAction> onFormatAction;

  /// Backs out of a reply or edit; false when there was nothing to cancel.
  final bool Function() onCancel;

  /// Reads the send shortcut at key time, see [messageEnterActionIn].
  final MessageEnterAction? Function(KeyEvent event) enterAction;

  const ComposerKeyHandler({
    required this.controller,
    required this.onSend,
    required this.onFormatAction,
    required this.onCancel,
    required this.enterAction,
  });

  KeyEventResult handle(FocusNode node, KeyEvent event) {
    // The IME has not committed yet: Enter picks a candidate and Esc drops
    // the composition, so neither the composer nor any shortcut may act.
    if (controller.value.isImeComposing) {
      return KeyEventResult.skipRemainingHandlers;
    }
    if (event is KeyUpEvent) {
      return KeyEventResult.ignored;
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
}
