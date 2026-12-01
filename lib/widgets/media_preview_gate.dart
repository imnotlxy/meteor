import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/services/account_scope.dart';

enum HiddenMediaKind { image, video }

/// Builds an image or video only once [MediaPreviewPolicy] lets it show, so
/// that nothing of hidden media is downloaded. Until then a placeholder of
/// the same size stands in; tapping it reveals this one message.
class MediaPreviewGate extends StatelessWidget {
  final String roomId;
  final String messageId;
  final bool isOwn;
  final HiddenMediaKind kind;
  final double width;
  final double height;

  /// Small thumbnails, such as a search result's, only show that something
  /// is hidden; their row already has a tap of its own.
  final bool revealsOnTap;
  final WidgetBuilder builder;

  @visibleForTesting
  final MediaPreviewPolicy? policy;

  const MediaPreviewGate({
    super.key,
    required this.roomId,
    required this.messageId,
    required this.isOwn,
    required this.kind,
    required this.width,
    required this.height,
    this.revealsOnTap = true,
    required this.builder,
    this.policy,
  });

  @override
  Widget build(BuildContext context) {
    final policy = this.policy ?? context.account.mediaPreviews;
    return ListenableBuilder(
      listenable: policy,
      builder: (context, _) {
        final shows = policy.shows(
          roomId: roomId,
          messageId: messageId,
          isOwn: isOwn,
        );
        if (shows) {
          return builder(context);
        }
        return _HiddenMediaPlaceholder(
          kind: kind,
          width: width,
          height: height,
          onReveal: revealsOnTap ? () => policy.reveal(messageId) : null,
        );
      },
    );
  }
}

class _HiddenMediaPlaceholder extends StatelessWidget {
  /// Below this the label does not fit next to the icon.
  static const double _labelMinWidth = 120;

  final HiddenMediaKind kind;
  final double width;
  final double height;
  final VoidCallback? onReveal;

  const _HiddenMediaPlaceholder({
    required this.kind,
    required this.width,
    required this.height,
    required this.onReveal,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final label = switch (kind) {
      HiddenMediaKind.image => l10n.mediaPreviewShowImage,
      HiddenMediaKind.video => l10n.mediaPreviewShowVideo,
    };
    final icon = switch (kind) {
      HiddenMediaKind.image => Icons.image_outlined,
      HiddenMediaKind.video => Icons.videocam_outlined,
    };
    final onReveal = this.onReveal;
    final showsLabel = onReveal != null && width >= _labelMinWidth;
    final content = showsLabel
        ? FilledButton.tonalIcon(
            onPressed: onReveal,
            icon: Icon(icon),
            label: Text(label),
          )
        : Icon(icon, color: colorScheme.onSurfaceVariant);
    final placeholder = SizedBox(
      width: width,
      height: height,
      child: ColoredBox(
        color: colorScheme.surfaceContainerHighest,
        child: Center(child: content),
      ),
    );
    if (onReveal == null) {
      return Semantics(label: l10n.mediaPreviewHidden, child: placeholder);
    }
    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      onTap: onReveal,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onReveal,
          child: placeholder,
        ),
      ),
    );
  }
}
