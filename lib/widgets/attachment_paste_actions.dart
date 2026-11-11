import 'dart:async';

import 'package:material_ui/material_ui.dart';

/// The images a keyboard may insert into the composer, which are sent as
/// they are.
const pastedImageMimeTypes = [
  'image/png',
  'image/jpeg',
  'image/gif',
  'image/webp',
];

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

/// The context menu's [items] with its paste button asking
/// [onPasteAttachments] first, as the paste shortcut does. Without text on
/// the clipboard the menu has no paste button, so one is added when
/// [clipboardMayHoldAttachment]; it pastes text when the clipboard turns out
/// to hold text after all.
List<ContextMenuButtonItem> withAttachmentPaste(
  List<ContextMenuButtonItem> items, {
  required EditableTextState editableTextState,
  required Future<bool> Function() onPasteAttachments,
  required bool clipboardMayHoldAttachment,
}) {
  Future<void> paste(VoidCallback? pasteText) async {
    editableTextState.hideToolbar();
    if (await onPasteAttachments() || !editableTextState.mounted) {
      return;
    }
    if (pasteText != null) {
      pasteText();
    } else {
      unawaited(editableTextState.pasteText(SelectionChangedCause.toolbar));
    }
  }

  final hasPaste = items.any(
    (item) => item.type == ContextMenuButtonType.paste,
  );
  final result = [
    for (final item in items)
      if (item.type == ContextMenuButtonType.paste)
        item.copyWith(onPressed: () => unawaited(paste(item.onPressed)))
      else
        item,
  ];
  if (!hasPaste && clipboardMayHoldAttachment) {
    final selectAll = result.indexWhere(
      (item) => item.type == ContextMenuButtonType.selectAll,
    );
    result.insert(
      selectAll < 0 ? result.length : selectAll,
      ContextMenuButtonItem(
        type: ContextMenuButtonType.paste,
        onPressed: () => unawaited(paste(null)),
      ),
    );
  }
  return result;
}
