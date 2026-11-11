/// Rich text editing for the message composer: a [TextEditingController]
/// that keeps formatting ranges in sync with edits and paints them live, plus
/// the selection menu, desktop toolbar, shortcuts and link dialog that apply
/// formatting to the selected text.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/widgets/attachment_paste_actions.dart';
import 'package:meteor/widgets/emoji_spans.dart';
import 'package:meteor/widgets/inline_code_background.dart';
import 'package:meteor_files/meteor_files.dart';

/// Holds the composer text together with its [FormattedText] spans.
class FormattingTextEditingController extends TextEditingController {
  FormattingTextEditingController({super.text})
    : _formatted = FormattedText(text ?? '');

  FormattedText _formatted;

  FormattedText get formattedText => _formatted;

  /// Replaces text and formatting at once, putting the caret at the end.
  set formattedText(FormattedText formatted) {
    _formatted = formatted;
    super.value = TextEditingValue(
      text: formatted.text,
      selection: TextSelection.collapsed(offset: formatted.text.length),
    );
  }

  @override
  set value(TextEditingValue newValue) {
    if (newValue.text != _formatted.text) {
      final selection = newValue.selection;
      _formatted = _formatted.applyTextChange(
        newValue.text,
        cursor: selection.isValid && selection.isCollapsed
            ? selection.baseOffset
            : null,
      );
    }
    super.value = newValue;
  }

  bool get hasFormattableSelection =>
      selection.isValid && !selection.isCollapsed;

  /// Whether the whole selection already has [format].
  bool isFormatActive(TextFormat format) =>
      hasFormattableSelection &&
      _formatted.isFormatted(format, selection.start, selection.end);

  /// The link URL inside the selection, if any.
  String? get selectedLink => selection.isValid
      ? _formatted.linkAt(selection.start, selection.end)
      : null;

  /// The inline code ranges, painted by [FormattingCodeBackdrop] rather than
  /// [buildTextSpan]; empty while the text is not the formatted one, as
  /// [buildTextSpan] then shows it without formatting.
  List<TextRange> get codeRanges => _formatted.text == text
      ? [
          for (final span in _formatted.spansOf(TextFormat.code))
            TextRange(start: span.start, end: span.end),
        ]
      : const [];

  String get selectedText =>
      hasFormattableSelection ? selection.textInside(text) : '';

  void toggleFormat(TextFormat format) {
    if (!hasFormattableSelection) return;
    _updateFormatting(
      _formatted.toggle(format, selection.start, selection.end),
    );
  }

  /// Links the selection to [url], or removes links from it when null.
  void setLink(String? url) {
    if (!hasFormattableSelection) return;
    _updateFormatting(_formatted.setLink(selection.start, selection.end, url));
  }

  void clearFormatting() {
    if (!hasFormattableSelection) return;
    _updateFormatting(_formatted.removeFormats(selection.start, selection.end));
  }

  void _updateFormatting(FormattedText formatted) {
    if (formatted == _formatted) return;
    _formatted = formatted;
    notifyListeners();
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final fonts = AppFonts.of(context);
    return withEmojiFont(
      _buildFormattedSpan(context, style, withComposing, fonts),
      fonts.emoji,
    ) as TextSpan;
  }

  TextSpan _buildFormattedSpan(
    BuildContext context,
    TextStyle? style,
    bool withComposing,
    AppFonts fonts,
  ) {
    final formatted = _formatted;
    if (!formatted.hasFormatting || formatted.text != text) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }

    final colorScheme = Theme.of(context).colorScheme;
    final composing = withComposing && value.isComposingRangeValid
        ? value.composing
        : TextRange.empty;
    final quotes = formatted.quoteBlocks();
    final boundaries = <int>{0, text.length};
    for (final span in formatted.spans) {
      boundaries
        ..add(span.start)
        ..add(span.end);
    }
    for (final quote in quotes) {
      boundaries
        ..add(quote.start)
        ..add(quote.end);
    }
    if (composing.isValid) {
      boundaries
        ..add(composing.start)
        ..add(composing.end);
    }
    final sorted = boundaries.toList()..sort();

    final children = <TextSpan>[];
    for (var i = 0; i < sorted.length - 1; i++) {
      final start = sorted[i];
      final end = sorted[i + 1];
      if (start >= end) continue;
      final formats = {
        for (final span in formatted.spans)
          if (span.format != TextFormat.quote &&
              span.start <= start &&
              span.end >= end)
            span.format,
        if (quotes.any((quote) => quote.start <= start && quote.end >= end))
          TextFormat.quote,
      };
      final isComposing =
          composing.isValid && composing.start <= start && composing.end >= end;
      children.add(
        TextSpan(
          text: text.substring(start, end),
          style: _styleFor(formats, isComposing, colorScheme, fonts),
        ),
      );
    }
    return TextSpan(style: style, children: children);
  }

  TextStyle? _styleFor(
    Set<TextFormat> formats,
    bool isComposing,
    ColorScheme colorScheme,
    AppFonts fonts,
  ) {
    if (formats.isEmpty && !isComposing) return null;
    final decorations = [
      if (formats.contains(TextFormat.underline) ||
          formats.contains(TextFormat.link) ||
          isComposing)
        TextDecoration.underline,
      if (formats.contains(TextFormat.strikethrough))
        TextDecoration.lineThrough,
    ];
    final isCode = formats.contains(TextFormat.code);
    final isQuote = formats.contains(TextFormat.quote);
    // Spoilers stay readable while composing, but on a distinct tint so it is
    // clear which part will be masked.
    final isSpoiler = formats.contains(TextFormat.spoiler);
    return TextStyle(
      fontWeight: formats.contains(TextFormat.bold) ? FontWeight.w700 : null,
      fontStyle: formats.contains(TextFormat.italic) ? FontStyle.italic : null,
      fontFamily: isCode ? fonts.monospace : null,
      fontFamilyFallback: isCode ? fonts.monospaceFontFamilyFallback : null,
      decoration: decorations.isEmpty
          ? null
          : TextDecoration.combine(decorations),
      color: isSpoiler
          ? colorScheme.onTertiaryContainer
          : formats.contains(TextFormat.link)
          ? colorScheme.primary
          : isQuote
          ? colorScheme.onSecondaryContainer
          : null,
      backgroundColor: isSpoiler
          ? colorScheme.tertiaryContainer
          : isQuote && !isCode
          ? colorScheme.secondaryContainer
          : null,
    );
  }
}

/// Paints the inline code backgrounds of [controller] behind [child], the
/// [TextField] it edits.
class FormattingCodeBackdrop extends StatelessWidget {
  final FormattingTextEditingController controller;
  final Widget child;

  const FormattingCodeBackdrop({
    super.key,
    required this.controller,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return InlineCodeBackdrop(
      ranges: () => controller.codeRanges,
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      repaint: controller,
      child: child,
    );
  }
}

/// A formatting command offered by the selection menu, toolbar and keyboard
/// shortcuts.
enum FormatAction {
  bold(Icons.format_bold_rounded, TextFormat.bold),
  italic(Icons.format_italic_rounded, TextFormat.italic),
  underline(Icons.format_underlined_rounded, TextFormat.underline),
  strikethrough(Icons.format_strikethrough_rounded, TextFormat.strikethrough),
  code(Icons.code_rounded, TextFormat.code),
  spoiler(Icons.visibility_off_rounded, TextFormat.spoiler),
  link(Icons.link_rounded, TextFormat.link),
  quote(Icons.format_quote_rounded, TextFormat.quote),
  clear(Icons.format_clear_rounded, null);

  const FormatAction(this.icon, this.format);

  final IconData icon;
  final TextFormat? format;

  String label(AppLocalizations l10n) {
    return switch (this) {
      bold => l10n.formattingBold,
      italic => l10n.formattingItalic,
      underline => l10n.formattingUnderline,
      strikethrough => l10n.formattingStrikethrough,
      code => l10n.formattingMonospace,
      spoiler => l10n.formattingSpoiler,
      link => l10n.formattingLink,
      quote => l10n.formattingQuote,
      clear => l10n.formattingClear,
    };
  }

  String shortcutLabel(TargetPlatform platform) {
    final isApple =
        platform == TargetPlatform.macOS || platform == TargetPlatform.iOS;
    final primary = isApple ? '⌘' : 'Ctrl+';
    final shift = isApple ? '⇧' : 'Shift+';
    return switch (this) {
      bold => '${primary}B',
      italic => '${primary}I',
      underline => '${primary}U',
      strikethrough => '$primary${shift}X',
      code => '$primary${shift}M',
      spoiler => '$primary${shift}P',
      link => '${primary}K',
      quote => '$primary$shift.',
      clear => '$primary${shift}N',
    };
  }
}

/// Maps Telegram Desktop style formatting shortcuts to actions.
FormatAction? formatActionForKeyEvent(KeyEvent event) {
  if (event is! KeyDownEvent) return null;
  final keyboard = HardwareKeyboard.instance;
  final isApple =
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.iOS;
  final primaryPressed = isApple
      ? keyboard.isMetaPressed
      : keyboard.isControlPressed;
  if (!primaryPressed || keyboard.isAltPressed) return null;
  final shift = keyboard.isShiftPressed;
  final key = event.logicalKey;
  if (!shift) {
    if (key == LogicalKeyboardKey.keyB) return FormatAction.bold;
    if (key == LogicalKeyboardKey.keyI) return FormatAction.italic;
    if (key == LogicalKeyboardKey.keyU) return FormatAction.underline;
    if (key == LogicalKeyboardKey.keyK) return FormatAction.link;
    return null;
  }
  if (key == LogicalKeyboardKey.keyX) return FormatAction.strikethrough;
  if (key == LogicalKeyboardKey.keyM) return FormatAction.code;
  if (key == LogicalKeyboardKey.keyP) return FormatAction.spoiler;
  if (key == LogicalKeyboardKey.keyN) return FormatAction.clear;
  if (key == LogicalKeyboardKey.period || key == LogicalKeyboardKey.greater) {
    return FormatAction.quote;
  }
  return null;
}

/// Applies [action] to the selection of [controller]; links ask for a URL.
Future<void> applyFormatAction(
  BuildContext context,
  FormattingTextEditingController controller,
  FormatAction action, {
  FocusNode? focusNode,
}) async {
  if (!controller.hasFormattableSelection) return;
  switch (action) {
    case FormatAction.clear:
      controller.clearFormatting();
    case FormatAction.link:
      final selection = controller.selection;
      final result = await showFormattingLinkDialog(
        context,
        initialUrl: controller.selectedLink,
        selectedText: controller.selectedText,
      );
      if (result == null) {
        focusNode?.requestFocus();
        return;
      }
      if (controller.text.length < selection.end) return;
      controller.selection = selection;
      controller.setLink(result.isEmpty ? null : result);
      focusNode?.requestFocus();
    case _:
      controller.toggleFormat(action.format!);
  }
}

/// Asks for a link URL. Returns null when cancelled and an empty string when
/// the user removes the existing link.
Future<String?> showFormattingLinkDialog(
  BuildContext context, {
  String? initialUrl,
  String selectedText = '',
}) {
  return showDialog<String>(
    context: context,
    builder: (context) => _LinkDialog(
      initialUrl:
          initialUrl ?? (_looksLikeUrl(selectedText) ? selectedText : ''),
      canRemove: initialUrl != null,
    ),
  );
}

bool _looksLikeUrl(String text) => RegExp(
  r'^(https?://|www\.)\S+$',
  caseSensitive: false,
).hasMatch(text.trim());

/// Adds `https://` to scheme-less input such as `example.com/page`.
@visibleForTesting
String? normalizeLinkUrl(String input) {
  final trimmed = input.trim();
  if (trimmed.isEmpty || trimmed.contains(RegExp(r'\s'))) return null;
  final hasScheme = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:').hasMatch(trimmed);
  final url = hasScheme ? trimmed : 'https://$trimmed';
  final uri = Uri.tryParse(url);
  if (uri == null || (uri.hasAuthority && uri.host.isEmpty)) return null;
  return url;
}

class _LinkDialog extends StatefulWidget {
  const _LinkDialog({required this.initialUrl, required this.canRemove});

  final String initialUrl;
  final bool canRemove;

  @override
  State<_LinkDialog> createState() => _LinkDialogState();
}

class _LinkDialogState extends State<_LinkDialog> {
  late final TextEditingController _urlController = TextEditingController(
    text: widget.initialUrl,
  );
  String? _error;

  @override
  void dispose() {
    _urlController.dispose();
    super.dispose();
  }

  void _submit() {
    final url = normalizeLinkUrl(_urlController.text);
    if (url == null) {
      setState(() => _error = context.l10n.formattingInvalidUrl);
      return;
    }
    Navigator.of(context).pop(url);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return AlertDialog(
      icon: const Icon(Icons.link_rounded),
      title: Text(
        widget.canRemove ? l10n.formattingEditLink : l10n.formattingAddLink,
      ),
      content: TextField(
        controller: _urlController,
        autofocus: true,
        keyboardType: TextInputType.url,
        textInputAction: TextInputAction.done,
        decoration: InputDecoration(
          labelText: l10n.formattingUrlLabel,
          hintText: 'https://example.com',
          errorText: _error,
          border: const OutlineInputBorder(),
        ),
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        if (widget.canRemove)
          TextButton(
            onPressed: () => Navigator.of(context).pop(''),
            child: Text(l10n.remove),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        FilledButton(onPressed: _submit, child: Text(l10n.formattingApplyLink)),
      ],
    );
  }
}

/// The text selection menu with an extra "Format" entry that swaps the menu
/// for the formatting actions, like Telegram does. With
/// [onPasteAttachments] its paste button pastes attachments too.
class FormattingContextMenu extends StatefulWidget {
  const FormattingContextMenu({
    super.key,
    required this.editableTextState,
    required this.onAction,
    this.onPasteAttachments,
  });

  final EditableTextState editableTextState;
  final ValueChanged<FormatAction> onAction;
  final Future<bool> Function()? onPasteAttachments;

  @override
  State<FormattingContextMenu> createState() => _FormattingContextMenuState();
}

class _FormattingContextMenuState extends State<FormattingContextMenu> {
  bool _showFormats = false;
  bool _clipboardMayHoldAttachment = false;

  @override
  void initState() {
    super.initState();
    if (widget.onPasteAttachments != null) {
      unawaited(_checkClipboard());
    }
  }

  Future<void> _checkClipboard() async {
    final mayHold = await AttachmentTransfer.instance
        .clipboardMayHoldAttachment();
    if (mounted && mayHold) {
      setState(() => _clipboardMayHoldAttachment = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final editableTextState = widget.editableTextState;
    final selection = editableTextState.textEditingValue.selection;
    final canFormat = selection.isValid && !selection.isCollapsed;
    final l10n = context.l10n;

    final buttonItems = _showFormats && canFormat
        ? [
            for (final action in FormatAction.values)
              ContextMenuButtonItem(
                label: action.label(l10n),
                onPressed: () {
                  editableTextState.hideToolbar();
                  widget.onAction(action);
                },
              ),
          ]
        : [
            ..._editableButtonItems(editableTextState),
            if (canFormat)
              ContextMenuButtonItem(
                label: l10n.formattingFormatMenuItem,
                onPressed: () => setState(() => _showFormats = true),
              ),
          ];

    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: editableTextState.contextMenuAnchors,
      buttonItems: buttonItems,
    );
  }

  List<ContextMenuButtonItem> _editableButtonItems(
    EditableTextState editableTextState,
  ) {
    final items = editableTextState.contextMenuButtonItems;
    final onPasteAttachments = widget.onPasteAttachments;
    if (onPasteAttachments == null) {
      return items;
    }
    return withAttachmentPaste(
      items,
      editableTextState: editableTextState,
      onPasteAttachments: onPasteAttachments,
      clipboardMayHoldAttachment: _clipboardMayHoldAttachment,
    );
  }
}

/// A row of formatting toggles shown above the composer while text is
/// selected on desktop.
class FormattingToolbar extends StatelessWidget {
  const FormattingToolbar({
    super.key,
    required this.controller,
    required this.onAction,
  });

  final FormattingTextEditingController controller;
  final ValueChanged<FormatAction> onAction;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final platform = Theme.of(context).platform;
    final l10n = context.l10n;

    // Taps on the toolbar must neither unfocus the composer nor move focus to
    // the buttons, or the selection being formatted would be lost.
    return TextFieldTapRegion(
      child: ExcludeFocus(
        child: Container(
          decoration: BoxDecoration(
            color: colorScheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(18),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: ListenableBuilder(
              listenable: controller,
              builder: (context, _) => Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final action in FormatAction.values) ...[
                    if (action == FormatAction.link ||
                        action == FormatAction.clear)
                      SizedBox(
                        height: 20,
                        child: VerticalDivider(
                          width: 12,
                          color: colorScheme.outlineVariant,
                        ),
                      ),
                    IconButton(
                      icon: Icon(action.icon),
                      tooltip: l10n.formattingActionTooltip(
                        action.label(l10n),
                        action.shortcutLabel(platform),
                      ),
                      isSelected: action == FormatAction.link
                          ? controller.selectedLink != null
                          : action.format != null &&
                                controller.isFormatActive(action.format!),
                      onPressed: () => onAction(action),
                      iconSize: 20,
                      visualDensity: VisualDensity.compact,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
