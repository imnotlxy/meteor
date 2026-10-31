import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/playback_problem.dart';
import 'package:meteor/theme/app_fonts.dart';

const String _flatpakCodecsCommand =
    'flatpak install flathub org.freedesktop.Platform.codecs-extra';

/// Explains in place why media cannot be played and how to fix it, e.g.
/// which codecs to install. [compact] fits it under a voice message.
class PlaybackProblemView extends StatelessWidget {
  final PlaybackProblem problem;
  final bool compact;
  final Color? color;

  /// Offers saving the file to open it elsewhere.
  final VoidCallback? onDownload;

  const PlaybackProblemView({
    super.key,
    required this.problem,
    this.compact = false,
    this.color,
    this.onDownload,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final foreground = color ?? theme.colorScheme.onSurface;
    final secondary = foreground.withValues(alpha: 0.76);
    final (title, body) = switch (problem) {
      MissingCodecs() => (
        l10n.playbackMissingCodecsTitle,
        runsInFlatpak
            ? l10n.playbackInstallCodecsFlatpak
            : l10n.playbackInstallCodecsSystem,
      ),
      PlayerUnavailable() => (
        l10n.playbackUnavailableTitle,
        l10n.playbackUnavailableBody,
      ),
      MediaNotPlayable() => (l10n.playbackFailedTitle, l10n.playbackFailedBody),
      MediaTooLarge() => (
        l10n.playbackTooLargeTitle,
        l10n.playbackTooLargeBody,
      ),
    };
    final missing = switch (problem) {
      MissingCodecs(:final descriptions) when descriptions.isNotEmpty =>
        l10n.playbackMissingCodecsList(descriptions.join(', ')),
      _ => null,
    };
    final showsCommand = problem is MissingCodecs && runsInFlatpak;
    final titleStyle =
        (compact ? theme.textTheme.labelLarge : theme.textTheme.titleMedium)
            ?.copyWith(color: foreground);
    final bodyStyle =
        (compact ? theme.textTheme.bodySmall : theme.textTheme.bodyMedium)
            ?.copyWith(color: secondary);
    final alignment = compact
        ? CrossAxisAlignment.start
        : CrossAxisAlignment.center;
    final textAlign = compact ? TextAlign.start : TextAlign.center;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: alignment,
      children: [
        if (!compact) ...[
          Icon(Icons.videocam_off_outlined, size: 48, color: secondary),
          const SizedBox(height: 12),
        ],
        Text(title, style: titleStyle, textAlign: textAlign),
        SizedBox(height: compact ? 2 : 8),
        if (missing != null) ...[
          Text(missing, style: bodyStyle, textAlign: textAlign),
          SizedBox(height: compact ? 2 : 6),
        ],
        Text(body, style: bodyStyle, textAlign: textAlign),
        if (showsCommand) ...[
          SizedBox(height: compact ? 4 : 8),
          _CommandLine(command: _flatpakCodecsCommand, color: foreground),
        ],
        if (onDownload case final onDownload?) ...[
          const SizedBox(height: 16),
          FilledButton.tonalIcon(
            onPressed: onDownload,
            icon: const Icon(Icons.download_outlined),
            label: Text(l10n.playbackDownload),
          ),
        ],
      ],
    );
  }
}

class _CommandLine extends StatelessWidget {
  final String command;
  final Color color;

  const _CommandLine({required this.command, required this.color});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Padding(
              padding: const EdgeInsetsDirectional.only(start: 10),
              child: SelectableText(
                command,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: color,
                  fontFamily: AppFonts.of(context).monospace,
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: MaterialLocalizations.of(context).copyButtonLabel,
            iconSize: 18,
            color: color,
            onPressed: () => Clipboard.setData(ClipboardData(text: command)),
            icon: const Icon(Icons.copy_rounded),
          ),
        ],
      ),
    );
  }
}
