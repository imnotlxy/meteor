import 'dart:async';

import 'package:material_ui/material_ui.dart';

/// Lets a text field below it paste attachments: the paste shortcut first
/// asks [onPasteAttachments], and only when that returns false (the
/// clipboard holds just text) does the field paste as usual.
class AttachmentPasteActions extends StatelessWidget {
  /// Returns whether the clipboard was taken as attachments.
  final Future<bool> Function()? onPasteAttachments;
  final Widget child;

  const AttachmentPasteActions({
    super.key,
    required this.onPasteAttachments,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final onPasteAttachments = this.onPasteAttachments;
    // The Actions stays even without a handler: dropping it would remount a
    // focused text field, whose new state never opens a text input
    // connection, so typed characters would be lost.
    return Actions(
      actions: {
        if (onPasteAttachments != null)
          PasteTextIntent: _AttachmentPasteAction(onPasteAttachments),
      },
      child: child,
    );
  }
}

/// Overrides the text field's own paste action, which it keeps as
/// [callingAction] to fall back to.
class _AttachmentPasteAction extends Action<PasteTextIntent> {
  final Future<bool> Function() onPasteAttachments;

  _AttachmentPasteAction(this.onPasteAttachments);

  @override
  bool get isActionEnabled => callingAction?.isActionEnabled ?? true;

  @override
  Object? invoke(PasteTextIntent intent) {
    unawaited(_paste(callingAction, intent));
    return null;
  }

  Future<void> _paste(
    Action<PasteTextIntent>? pasteText,
    PasteTextIntent intent,
  ) async {
    if (await onPasteAttachments()) {
      return;
    }
    if (pasteText != null && pasteText.isActionEnabled) {
      pasteText.invoke(intent);
    }
  }
}
