import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/widgets/content_width.dart';
import 'package:url_launcher/url_launcher.dart';

/// The privacy policy is kept once, as `PRIVACY.md` at the root of the
/// repository, and bundled from there.
const privacyPolicyAsset = 'PRIVACY.md';

/// Shows the privacy policy bundled with the app, so that it can be read
/// offline and always matches the version it describes.
class PrivacyPolicyPage extends StatefulWidget {
  const PrivacyPolicyPage({super.key});

  @override
  State<PrivacyPolicyPage> createState() => _PrivacyPolicyPageState();
}

class _PrivacyPolicyPageState extends State<PrivacyPolicyPage> {
  late final Future<List<md.Node>> _document = rootBundle
      .loadString(privacyPolicyAsset)
      .then(parsePolicy);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.aboutPrivacyPolicy)),
      body: FutureBuilder(
        future: _document,
        builder: (context, snapshot) {
          final document = snapshot.data;
          if (document == null) {
            return const Center(child: CircularProgressIndicator());
          }
          return MarkdownDocumentView(nodes: document);
        },
      ),
    );
  }
}

/// Parses the policy, leaving out its top heading, which the app bar of the
/// page already shows.
@visibleForTesting
List<md.Node> parsePolicy(String markdown) {
  final nodes = md.Document(encodeHtml: false).parse(markdown);
  return nodes
      .skipWhile((node) => node is md.Element && node.tag == 'h1')
      .toList();
}

/// A selectable rendering of the headings, paragraphs, lists, emphasis,
/// inline code and links of a Markdown document, which is all the policy
/// uses.
@visibleForTesting
class MarkdownDocumentView extends StatefulWidget {
  const MarkdownDocumentView({required this.nodes, super.key});

  final List<md.Node> nodes;

  @override
  State<MarkdownDocumentView> createState() => _MarkdownDocumentViewState();
}

class _MarkdownDocumentViewState extends State<MarkdownDocumentView> {
  /// One per link target, kept for the life of the view, as a span's
  /// recognizer must outlive the build that made the span.
  final _linkRecognizers = <Uri, TapGestureRecognizer>{};

  @override
  void dispose() {
    for (final recognizer in _linkRecognizers.values) {
      recognizer.dispose();
    }
    super.dispose();
  }

  TapGestureRecognizer _linkRecognizer(Uri url) => _linkRecognizers.putIfAbsent(
    url,
    () =>
        TapGestureRecognizer()
          ..onTap = () => launchUrl(url, mode: LaunchMode.externalApplication),
  );

  @override
  Widget build(BuildContext context) {
    final blocks = _Blocks(
      theme: Theme.of(context),
      linkRecognizer: _linkRecognizer,
    ).build(widget.nodes);
    return SelectionArea(
      child: ContentWidthPadding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        builder: (context, padding) =>
            ListView(padding: padding, children: blocks),
      ),
    );
  }
}

class _Blocks {
  _Blocks({required this.theme, required this.linkRecognizer});

  final ThemeData theme;

  AppFonts get fonts =>
      theme.extension<AppFonts>() ?? AppFonts.platformDefault();
  final TapGestureRecognizer Function(Uri url) linkRecognizer;

  TextTheme get _text => theme.textTheme;

  List<Widget> build(List<md.Node> nodes) => [
    for (final node in nodes) ?_block(node),
  ];

  Widget? _block(md.Node node) {
    if (node is md.Text) return _paragraph(node.text);
    if (node is! md.Element) return null;
    final children = node.children ?? const [];
    return switch (node.tag) {
      'h1' => _heading(children, _text.headlineSmall, top: 24),
      'h2' => _heading(children, _text.titleLarge, top: 24),
      'h3' ||
      'h4' ||
      'h5' ||
      'h6' => _heading(children, _text.titleMedium, top: 16),
      'p' => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text.rich(_inline(children, _text.bodyLarge)),
      ),
      'ul' || 'ol' => _list(node),
      'blockquote' || 'li' => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: build(children),
      ),
      'hr' => const Divider(height: 32),
      _ => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(node.textContent, style: _text.bodyLarge),
      ),
    };
  }

  Widget _paragraph(String text) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Text(text, style: _text.bodyLarge),
  );

  Widget _heading(
    List<md.Node> children,
    TextStyle? style, {
    required double top,
  }) => Padding(
    padding: EdgeInsets.only(top: top, bottom: 4),
    child: Semantics(header: true, child: Text.rich(_inline(children, style))),
  );

  Widget _list(md.Element list) {
    final ordered = list.tag == 'ol';
    final start = int.tryParse(list.attributes['start'] ?? '') ?? 1;
    final items = (list.children ?? const []).whereType<md.Element>().toList();
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (index, item) in items.indexed)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: SizedBox(
                    width: 28,
                    child: Text(
                      ordered ? '${start + index}.' : '•',
                      style: _text.bodyLarge,
                    ),
                  ),
                ),
                Expanded(child: _listItem(item)),
              ],
            ),
        ],
      ),
    );
  }

  /// A tight list item holds its inline content directly, a loose one in
  /// paragraphs, and either may end in a nested list.
  Widget _listItem(md.Element item) {
    final children = item.children ?? const [];
    final firstBlock = children.indexWhere(_isBlock);
    final inline = firstBlock < 0 ? children : children.sublist(0, firstBlock);
    final blocks = firstBlock < 0
        ? const <md.Node>[]
        : children.sublist(firstBlock);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (inline.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text.rich(_inline(inline, _text.bodyLarge)),
          ),
        ...build(blocks),
      ],
    );
  }

  static const _blockTags = {
    'p', 'ul', 'ol', 'blockquote', 'pre', 'hr', 'table', //
    'h1', 'h2', 'h3', 'h4', 'h5', 'h6',
  };

  bool _isBlock(md.Node node) =>
      node is md.Element && _blockTags.contains(node.tag);

  TextSpan _inline(List<md.Node> nodes, TextStyle? style) =>
      TextSpan(style: style, children: [for (final node in nodes) _span(node)]);

  InlineSpan _span(md.Node node) {
    if (node is! md.Element) return TextSpan(text: node.textContent);
    final children = node.children ?? const [];
    final colorScheme = theme.colorScheme;
    return switch (node.tag) {
      'strong' => _inline(
        children,
        const TextStyle(fontWeight: FontWeight.bold),
      ),
      'em' => _inline(children, const TextStyle(fontStyle: FontStyle.italic)),
      'code' => TextSpan(
        text: node.textContent,
        style: fonts.monospaceStyle(
          TextStyle(backgroundColor: colorScheme.surfaceContainerHighest),
        ),
      ),
      'a' => _link(node, children),
      'br' => const TextSpan(text: '\n'),
      _ => _inline(children, null),
    };
  }

  InlineSpan _link(md.Element link, List<md.Node> children) {
    final url = Uri.tryParse(link.attributes['href'] ?? '');
    final style = TextStyle(
      color: theme.colorScheme.primary,
      decoration: TextDecoration.underline,
    );
    if (url == null || !url.hasScheme) return _inline(children, style);
    // A tap reaches only the recognizer of the span it lands on, so the link
    // is one span of its text.
    return TextSpan(
      text: link.textContent,
      style: style,
      recognizer: linkRecognizer(url),
      mouseCursor: SystemMouseCursors.click,
    );
  }
}
