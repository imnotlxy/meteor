import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';

/// Shows the text of [message] for selecting parts of it, which is the only
/// place mobile selects message text. [onCopyAll] copies all of it, and
/// [onReply] replies with a quote of what is selected; both close the sheet
/// first.
Future<void> showMessageTextSelectionSheet(
  BuildContext context,
  ChatMessage message, {
  required VoidCallback onCopyAll,
  required ValueChanged<String>? onReply,
}) {
  final colorScheme = Theme.of(context).colorScheme;
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    constraints: const BoxConstraints(maxWidth: 640),
    builder: (sheetContext) => SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          24,
          0,
          24,
          20 + MediaQuery.viewInsetsOf(sheetContext).bottom,
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.7,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      sheetContext.l10n.messageActionSelectText,
                      style: Theme.of(sheetContext).textTheme.titleMedium,
                    ),
                  ),
                  IconButton(
                    tooltip: sheetContext.l10n.messageCopyEntire,
                    onPressed: () {
                      Navigator.pop(sheetContext);
                      onCopyAll();
                    },
                    icon: const Icon(Icons.copy_all_outlined),
                  ),
                ],
              ),
              Text(
                sheetContext.l10n.messageSelectTextHint,
                style: Theme.of(sheetContext).textTheme.bodySmall
                    ?.copyWith(color: colorScheme.onSurfaceVariant),
              ),
              const SizedBox(height: 16),
              Flexible(
                child: SingleChildScrollView(
                  child: SelectableText(
                    message.body,
                    style: Theme.of(sheetContext).textTheme.bodyLarge,
                    contextMenuBuilder: (menuContext, editableTextState) =>
                        _quotingSelectionToolbar(
                          menuContext,
                          editableTextState,
                          onReply: onReply == null
                              ? null
                              : (selectedText) {
                                  Navigator.pop(sheetContext);
                                  onReply(selectedText);
                                },
                        ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// The sheet's selection toolbar, which can also reply with a quote of what
/// is selected.
Widget _quotingSelectionToolbar(
  BuildContext context,
  EditableTextState editableTextState, {
  required ValueChanged<String>? onReply,
}) {
  final value = editableTextState.textEditingValue;
  final selectedText = value.selection.isValid
      ? value.selection.textInside(value.text)
      : '';
  return AdaptiveTextSelectionToolbar.buttonItems(
    anchors: editableTextState.contextMenuAnchors,
    buttonItems: [
      if (onReply != null && selectedText.trim().isNotEmpty)
        ContextMenuButtonItem(
          label: context.l10n.messageActionReply,
          onPressed: () {
            editableTextState.hideToolbar();
            onReply(selectedText);
          },
        ),
      ...editableTextState.contextMenuButtonItems,
    ],
  );
}
