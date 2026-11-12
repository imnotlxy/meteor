// Asks which screen or window to share, where nothing of the system asks:
// each with a small picture of it, screens first.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/call/screen_share_platform.dart';
import 'package:meteor/widgets/loading_transition.dart';

/// Asks for the id of the source to share, `null` if the user picks none.
/// Whoever pushes it removes it once the share has nothing left to go to;
/// the thumbnails stop with it.
DialogRoute<String> screenSharePickerRoute(
  BuildContext context, {
  required Future<List<ScreenShareSource>> Function() sources,
}) => DialogRoute<String>(
  context: context,
  builder: (context) => ScreenShareSourceDialog(sources: sources),
);

class ScreenShareSourceDialog extends StatefulWidget {
  const ScreenShareSourceDialog({super.key, required this.sources});

  final Future<List<ScreenShareSource>> Function() sources;

  @override
  State<ScreenShareSourceDialog> createState() =>
      _ScreenShareSourceDialogState();
}

class _ScreenShareSourceDialogState extends State<ScreenShareSourceDialog> {
  late final Future<List<ScreenShareSource>> _sources = widget.sources();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AlertDialog(
      title: Text(l10n.callScreenSharePickerTitle),
      contentPadding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      content: SizedBox(
        width: 640,
        child: FutureBuilder(
          future: _sources,
          builder: (context, snapshot) => LoadingTransition(
            isLoading: !snapshot.hasData && !snapshot.hasError,
            child: _buildSources(l10n, snapshot),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
      ],
    );
  }

  Widget _buildSources(
    AppLocalizations l10n,
    AsyncSnapshot<List<ScreenShareSource>> snapshot,
  ) {
    if (snapshot.hasError) {
      return _Message(l10n.callScreenShareSourcesFailed);
    }
    final sources = snapshot.data;
    if (sources == null) {
      return const SizedBox(height: 160, child: DelayedProgressIndicator());
    }
    if (sources.isEmpty) {
      return _Message(l10n.callScreenShareNoSources);
    }
    return _SourceList(sources: sources);
  }
}

class _Message extends StatelessWidget {
  const _Message(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 120,
    child: Center(child: Text(text, textAlign: TextAlign.center)),
  );
}

class _SourceList extends StatelessWidget {
  const _SourceList({required this.sources});

  final List<ScreenShareSource> sources;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final screens = [
      for (final source in sources)
        if (source.kind == ScreenShareSourceKind.screen) source,
    ];
    final windows = [
      for (final source in sources)
        if (source.kind == ScreenShareSourceKind.window) source,
    ];
    List<Widget> section(String title, List<ScreenShareSource> list) => [
      Padding(
        padding: const EdgeInsets.only(top: 8, bottom: 8),
        child: Text(
          title,
          style: theme.textTheme.titleSmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
      GridView.extent(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        maxCrossAxisExtent: 200,
        mainAxisSpacing: 8,
        crossAxisSpacing: 8,
        childAspectRatio: 1.2,
        children: [
          for (final (index, source) in list.indexed)
            _SourceCard(
              key: ValueKey(('screen-share-source', source.id)),
              source: source,
              // What WebRTC calls a screen says nothing more than its place.
              name: source.kind == ScreenShareSourceKind.screen
                  ? l10n.callScreenShareScreen(index + 1)
                  : source.name,
            ),
        ],
      ),
    ];
    return SingleChildScrollView(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (screens.isNotEmpty)
            ...section(l10n.callScreenShareScreens, screens),
          if (windows.isNotEmpty)
            ...section(l10n.callScreenShareWindows, windows),
        ],
      ),
    );
  }
}

class _SourceCard extends StatefulWidget {
  const _SourceCard({super.key, required this.source, required this.name});

  final ScreenShareSource source;
  final String name;

  @override
  State<_SourceCard> createState() => _SourceCardState();
}

class _SourceCardState extends State<_SourceCard> {
  late final Stream<Uint8List> _thumbnails = widget.source.thumbnails();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final kind = widget.source.kind;
    return Card.outlined(
      clipBehavior: Clip.antiAlias,
      margin: EdgeInsets.zero,
      child: InkWell(
        onTap: () => Navigator.of(context).pop(widget.source.id),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: ColoredBox(
                color: colorScheme.surfaceContainerHighest,
                child: StreamBuilder(
                  stream: _thumbnails,
                  builder: (context, snapshot) {
                    final bytes = snapshot.data;
                    if (bytes == null) {
                      return Icon(
                        kind == ScreenShareSourceKind.screen
                            ? Icons.monitor_outlined
                            : Icons.web_asset_outlined,
                        size: 40,
                        color: colorScheme.onSurfaceVariant,
                      );
                    }
                    return Image.memory(
                      bytes,
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                      errorBuilder: (_, _, _) => const SizedBox.shrink(),
                    );
                  },
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
              child: Text(
                widget.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelLarge,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
