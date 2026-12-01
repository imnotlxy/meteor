/// The card under a message that previews the web page it links to.
library;

import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/link_preview.dart';
import 'package:meteor/pages/chat_room/chat_text_style.dart';
import 'package:meteor/services/link_previews.dart';
import 'package:meteor/services/media_autoplay.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:meteor/widgets/viewport_visibility.dart';
import 'package:meteor/services/account_scope.dart';

/// Whether the messages below may ask the homeserver for previews of the
/// pages they link to, which the settings decide by the room's encryption.
/// Without it, as in history shown read-only, only the previews senders
/// bundled with their messages are shown.
class LinkPreviewScope extends InheritedWidget {
  final String roomId;

  /// Null while the room's encryption is not known, which a message that
  /// would ask learns with [learnEncryption].
  final bool? asksHomeserver;

  /// Whether the user lets messages in encrypted rooms have previews, which
  /// Rust checks against what it knows of the room before it asks.
  final bool inEncryptedRooms;
  final VoidCallback learnEncryption;

  const LinkPreviewScope({
    super.key,
    required this.roomId,
    required this.asksHomeserver,
    required this.inEncryptedRooms,
    required this.learnEncryption,
    required super.child,
  });

  /// The scope above whose messages may ask; until that is known, none, and
  /// the room is asked about its encryption.
  static LinkPreviewScope? askingOf(BuildContext context) {
    final scope = context
        .dependOnInheritedWidgetOfExactType<LinkPreviewScope>();
    if (scope == null) {
      return null;
    }
    final asks = scope.asksHomeserver;
    if (asks == null) {
      scope.learnEncryption();
    }
    return asks ?? false ? scope : null;
  }

  @override
  bool updateShouldNotify(LinkPreviewScope oldWidget) =>
      roomId != oldWidget.roomId ||
      asksHomeserver != oldWidget.asksHomeserver ||
      inEncryptedRooms != oldWidget.inEncryptedRooms;
}

/// Builds a message with the preview of the page at [url], the first one it
/// links to in its own words, once there is one: the one its sender bundled
/// for that page when it has [bundled] previews (MSC4095), else the
/// homeserver's, asked for only once the message is on screen. An empty
/// [bundled] list is the sender saying it has none; one without an entry for
/// [url] says nothing about it. The preview's picture loads only once the
/// message was on screen, as [builder] is told.
class MessageLinkPreview extends StatefulWidget {
  final String? url;
  final List<LinkPreview>? bundled;
  final Widget Function(
    BuildContext context,
    LinkPreview? preview,
    bool loadsImage,
  )
  builder;

  const MessageLinkPreview({
    super.key,
    required this.url,
    required this.bundled,
    required this.builder,
  });

  @override
  State<MessageLinkPreview> createState() => _MessageLinkPreviewState();
}

class _MessageLinkPreviewState extends State<MessageLinkPreview> {
  late final LinkPreviews _previews = context.account.part(LinkPreviews.of);

  /// The page asked about while no answer that holds came back, so that it
  /// is asked once while this message is shown, not once per frame it is
  /// on screen.
  String? _askedUrl;

  /// Once on screen, the picture of a preview stays loaded.
  bool _wasOnScreen = false;

  @override
  Widget build(BuildContext context) {
    final url = widget.url;
    final bundled = widget.bundled;
    if (url == null || (bundled != null && bundled.isEmpty)) {
      return widget.builder(context, null, false);
    }
    final bundledPreview = bundled
        ?.where((preview) => preview.url == url)
        .firstOrNull;
    if (bundledPreview != null) {
      return ViewportVisibilityBuilder(
        builder: (context, isVisible) =>
            widget.builder(context, bundledPreview, _seen(isVisible)),
      );
    }
    final scope = LinkPreviewScope.askingOf(context);
    if (scope == null) {
      return widget.builder(context, null, false);
    }
    // Stays in the tree once answered, so the message is not built anew.
    return ViewportVisibilityBuilder(
      builder: (context, isVisible) {
        if (isVisible && !_previews.isFresh(url)) {
          _ask(scope, url);
        }
        return widget.builder(
          context,
          _previews.answered(url),
          _seen(isVisible),
        );
      },
    );
  }

  bool _seen(bool isVisible) => _wasOnScreen = _wasOnScreen || isVisible;

  void _ask(LinkPreviewScope scope, String url) {
    if (_askedUrl == url) {
      return;
    }
    _askedUrl = url;
    _previews
        .request(scope.roomId, url, inEncryptedRooms: scope.inEncryptedRooms)
        .then((_) {
          if (!mounted) {
            return;
          }
          // An answer that holds may be asked for again once it no longer
          // does; one that was not kept waits for the message to be shown
          // anew.
          if (_previews.isFresh(url)) {
            _askedUrl = null;
          }
          if (widget.url == url) {
            setState(() {});
          }
        });
  }
}

/// A web page's title, description, site and picture, which opens the page
/// when tapped. A long press or right click opens the message's menu, as on
/// a link in the text.
///
/// A page with a wide landscape picture shows it across the bubble, edge to
/// edge, above its site, title and description; any other page is a strip
/// with a small square of its picture, or of its site's initial. Which one
/// follows from the picture's size as the page or the homeserver gave it,
/// so the bubble does not change shape when the picture arrives.
class LinkPreviewCard extends StatelessWidget {
  /// How wide a card is under a message whose text is narrower.
  static const double preferredWidth = 360;
  static const double pictureAspectRatio = 1.91;
  static const double thumbnailExtent = 52;

  /// The narrowest a picture may be, in pixels, and the least its width may
  /// exceed its height by, to be shown across the bubble.
  static const int widePictureMinWidth = 400;
  static const double widePictureMinAspectRatio = 1.3;

  /// The bubble's padding beside its text, which the card reaches across to
  /// the bubble's edges.
  static const double bubbleInset = 14;

  final String roomId;
  final LinkPreview preview;
  final bool isMe;
  final double chatFontScale;
  final VoidCallback onOpen;

  /// Whether the picture is downloaded; until then only a copy cached
  /// already shows.
  final bool loadsImage;

  const LinkPreviewCard({
    super.key,
    required this.roomId,
    required this.preview,
    required this.isMe,
    required this.chatFontScale,
    required this.onOpen,
    required this.loadsImage,
  });

  /// Whether [preview] is shown with its picture across the bubble.
  static bool showsWidePicture(LinkPreview preview) {
    final width = preview.imageWidth;
    final height = preview.imageHeight;
    return preview.imageSource != null &&
        width != null &&
        height != null &&
        height > 0 &&
        width >= widePictureMinWidth &&
        width / height >= widePictureMinAspectRatio;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final colors = _CardColors(colorScheme, isMe: isMe);
    final isWide = showsWidePicture(preview);
    final overlay = WidgetStateProperty.resolveWith(
      (states) => colors.text.withValues(
        alpha: states.contains(WidgetState.hovered) ? 0.06 : 0.1,
      ),
    );
    final splashFactory = Motion.of(context).isReduced
        ? NoSplash.splashFactory
        : null;
    final borderRadius = isWide
        ? BorderRadius.zero
        : const BorderRadius.all(Radius.circular(14));
    final card = Material(
      color: isWide ? Colors.transparent : colors.strip,
      borderRadius: borderRadius,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        mouseCursor: SystemMouseCursors.click,
        overlayColor: overlay,
        splashFactory: splashFactory,
        onTap: onOpen,
        child: isWide ? _widePicture(colors) : _strip(colors),
      ),
    );
    return Semantics(
      button: true,
      label: context.l10n.linkPreviewOpen(preview.title ?? preview.host),
      excludeSemantics: true,
      child: isWide
          ? card
          : Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: card,
            ),
    );
  }

  TextStyle? _scaled(TextStyle? style) =>
      scaledChatTextStyleOrNull(style, chatFontScale);

  Widget _widePicture(_CardColors colors) {
    final title = preview.title;
    final description = preview.description;
    return Builder(
      builder: (context) {
        final textTheme = Theme.of(context).textTheme;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            LayoutBuilder(
              builder: (context, constraints) {
                final width = constraints.maxWidth;
                return _picture(width, width / pictureAspectRatio);
              },
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                bubbleInset,
                10,
                bubbleInset,
                0,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      _SiteInitial(
                        preview: preview,
                        extent: 16 * chatFontScale,
                        radius: 4,
                        colors: colors,
                        style: _scaled(textTheme.labelSmall),
                      ),
                      const SizedBox(width: 6),
                      Flexible(child: _site(textTheme, colors)),
                    ],
                  ),
                  if (title != null) ...[
                    const SizedBox(height: 3),
                    _title(textTheme, colors, title, maxLines: 2),
                  ],
                  if (description != null) ...[
                    const SizedBox(height: 3),
                    _description(textTheme, colors, description, maxLines: 2),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _strip(_CardColors colors) {
    final title = preview.title;
    final description = preview.description;
    return Builder(
      builder: (context) {
        final textTheme = Theme.of(context).textTheme;
        return Padding(
          padding: const EdgeInsets.all(8),
          child: Row(
            children: [
              if (preview.imageSource != null)
                _picture(
                  thumbnailExtent,
                  thumbnailExtent,
                  borderRadius: BorderRadius.circular(10),
                )
              else
                _SiteInitial(
                  preview: preview,
                  extent: thumbnailExtent,
                  radius: 10,
                  colors: colors,
                  style: textTheme.titleLarge,
                ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (title != null)
                      _title(textTheme, colors, title, maxLines: 1),
                    if (description != null) ...[
                      const SizedBox(height: 2),
                      _description(textTheme, colors, description, maxLines: 1),
                    ],
                    const SizedBox(height: 2),
                    _site(textTheme, colors),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _picture(
    double width,
    double height, {
    BorderRadius borderRadius = BorderRadius.zero,
  }) => MessageImagePreview(
    roomId: roomId,
    imageSource: preview.imageSource!,
    imageThumbnailSource: null,
    blurhash: null,
    width: width,
    height: height,
    borderRadius: borderRadius,
    fit: BoxFit.cover,
    copy: loadsImage ? TimelineImageCopy.thumbnail : TimelineImageCopy.none,
  );

  Widget _site(TextTheme textTheme, _CardColors colors) => Text(
    preview.domain,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: _scaled(textTheme.labelMedium?.copyWith(color: colors.secondary)),
  );

  Widget _title(
    TextTheme textTheme,
    _CardColors colors,
    String title, {
    required int maxLines,
  }) => Text(
    title,
    maxLines: maxLines,
    overflow: TextOverflow.ellipsis,
    style: _scaled(
      textTheme.bodyMedium?.copyWith(
        color: colors.text,
        fontWeight: FontWeight.w700,
        height: 1.3,
      ),
    ),
  );

  Widget _description(
    TextTheme textTheme,
    _CardColors colors,
    String description, {
    required int maxLines,
  }) => Text(
    description,
    maxLines: maxLines,
    overflow: TextOverflow.ellipsis,
    style: _scaled(
      textTheme.bodySmall?.copyWith(color: colors.secondary, height: 1.4),
    ),
  );
}

/// The colours of a card on an incoming or outgoing bubble.
class _CardColors {
  final Color text;
  final Color secondary;

  /// The strip's ground, a step from the bubble's own colour.
  final Color strip;
  final Color initial;
  final Color onInitial;

  factory _CardColors(ColorScheme colorScheme, {required bool isMe}) => isMe
      ? _CardColors._(
          text: colorScheme.onPrimary,
          secondary: colorScheme.onPrimary.withValues(alpha: 0.8),
          strip: Color.lerp(
            colorScheme.primary,
            colorScheme.primaryFixed,
            0.2,
          )!,
          initial: colorScheme.primaryContainer,
          onInitial: colorScheme.onPrimaryContainer,
        )
      : _CardColors._(
          text: colorScheme.onSurface,
          secondary: colorScheme.onSurfaceVariant,
          strip: colorScheme.surfaceContainerHighest,
          initial: colorScheme.primary,
          onInitial: colorScheme.onPrimary,
        );

  const _CardColors._({
    required this.text,
    required this.secondary,
    required this.strip,
    required this.initial,
    required this.onInitial,
  });
}

/// A square with the first letter of a page's site, where the page has no
/// picture or beside its site's name.
class _SiteInitial extends StatelessWidget {
  final LinkPreview preview;
  final double extent;
  final double radius;
  final _CardColors colors;
  final TextStyle? style;

  const _SiteInitial({
    required this.preview,
    required this.extent,
    required this.radius,
    required this.colors,
    required this.style,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: extent,
      height: extent,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: colors.initial,
        borderRadius: BorderRadius.circular(radius),
      ),
      child: Text(
        preview.initial,
        maxLines: 1,
        textScaler: TextScaler.noScaling,
        style: style?.copyWith(
          color: colors.onInitial,
          fontSize: extent * 0.6,
          height: 1,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

/// Lays out a message's [content] with the preview of the page it links to
/// under it. The preview is as wide as the content or [preferredWidth],
/// whichever is wider, so it spans the bubble; the content keeps its own
/// width at the start.
class MessageWithLinkPreview extends MultiChildRenderObjectWidget {
  final double gap;
  final double preferredWidth;
  final TextDirection textDirection;

  MessageWithLinkPreview({
    super.key,
    required this.gap,
    required this.preferredWidth,
    required this.textDirection,
    required Widget content,
    required Widget preview,
  }) : super(children: [content, preview]);

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderMessageWithLinkPreview(gap, preferredWidth, textDirection);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderObject renderObject,
  ) {
    renderObject as _RenderMessageWithLinkPreview
      ..gap = gap
      ..preferredWidth = preferredWidth
      ..textDirection = textDirection;
  }
}

class _MessageWithLinkPreviewParentData
    extends ContainerBoxParentData<RenderBox> {}

class _RenderMessageWithLinkPreview extends RenderBox
    with
        ContainerRenderObjectMixin<
          RenderBox,
          _MessageWithLinkPreviewParentData
        >,
        RenderBoxContainerDefaultsMixin<
          RenderBox,
          _MessageWithLinkPreviewParentData
        > {
  double _gap;
  double _preferredWidth;
  TextDirection _textDirection;

  _RenderMessageWithLinkPreview(
    this._gap,
    this._preferredWidth,
    this._textDirection,
  );

  set gap(double value) {
    if (_gap == value) return;
    _gap = value;
    markNeedsLayout();
  }

  set preferredWidth(double value) {
    if (_preferredWidth == value) return;
    _preferredWidth = value;
    markNeedsLayout();
  }

  set textDirection(TextDirection value) {
    if (_textDirection == value) return;
    _textDirection = value;
    markNeedsLayout();
  }

  RenderBox get _content => firstChild!;
  RenderBox get _preview => lastChild!;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _MessageWithLinkPreviewParentData) {
      child.parentData = _MessageWithLinkPreviewParentData();
    }
  }

  @override
  void performLayout() {
    final content = _content;
    final preview = _preview;
    content.layout(constraints.loosen(), parentUsesSize: true);
    final width = constraints.constrainWidth(
      math.max(content.size.width, _preferredWidth),
    );
    preview.layout(BoxConstraints.tightFor(width: width), parentUsesSize: true);
    size = constraints.constrain(
      Size(width, content.size.height + _gap + preview.size.height),
    );
    (content.parentData! as _MessageWithLinkPreviewParentData).offset = Offset(
      _textDirection == TextDirection.ltr ? 0 : size.width - content.size.width,
      0,
    );
    (preview.parentData! as _MessageWithLinkPreviewParentData).offset = Offset(
      0,
      content.size.height + _gap,
    );
  }

  @override
  double computeMinIntrinsicWidth(double height) =>
      _content.getMinIntrinsicWidth(height);

  @override
  double computeMaxIntrinsicWidth(double height) =>
      math.max(_content.getMaxIntrinsicWidth(height), _preferredWidth);

  @override
  double computeMinIntrinsicHeight(double width) =>
      _content.getMinIntrinsicHeight(width) +
      _gap +
      _preview.getMinIntrinsicHeight(width);

  @override
  double computeMaxIntrinsicHeight(double width) =>
      _content.getMaxIntrinsicHeight(width) +
      _gap +
      _preview.getMaxIntrinsicHeight(width);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}
