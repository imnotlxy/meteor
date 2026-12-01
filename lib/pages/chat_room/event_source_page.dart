import 'dart:async';

import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/event_source.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/widgets/content_width.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/services/account_scope.dart';

/// "View source" of the developer options: an event as the store holds it,
/// and for an encrypted one its clear copy or why there is none.
class EventSourcePage extends StatefulWidget {
  const EventSourcePage({
    required this.roomId,
    required this.eventId,
    super.key,
  });

  final String roomId;
  final String eventId;

  @override
  State<EventSourcePage> createState() => _EventSourcePageState();
}

class _EventSourcePageState extends State<EventSourcePage> with AccountScoped {
  late final Future<EventSource> _source = hub.eventSource(
    widget.roomId,
    widget.eventId,
  );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.eventSourceTitle)),
      body: FutureBuilder<EventSource>(
        future: _source,
        builder: (context, snapshot) =>
            LoadingTransition(child: _buildSource(context, snapshot)),
      ),
    );
  }

  Widget _buildSource(
    BuildContext context,
    AsyncSnapshot<EventSource> snapshot,
  ) {
    if (snapshot.data case final source?) {
      return _EventSourceView(source);
    }
    if (snapshot.hasError) {
      final l10n = context.l10n;
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: InlineError(switch (snapshot.error) {
            final HubException error => hubErrorMessage(
              l10n,
              l10n.eventSourceLoadFailed,
              error,
            ),
            _ => l10n.eventSourceLoadFailed,
          }),
        ),
      );
    }
    return const DelayedProgressIndicator();
  }
}

Future<void> _copy(BuildContext context, String text, String copied) async {
  final messenger = ScaffoldMessenger.of(context);
  await Clipboard.setData(ClipboardData(text: text));
  messenger.showSnackBar(SnackBar(content: Text(copied)));
}

class _EventSourceView extends StatelessWidget {
  const _EventSourceView(this.source);

  final EventSource source;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final decryptedJson = source.decryptedJson;
    final failure = source.decryptionFailure;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        for (final child in [
          _EventFacts(source),
          _JsonSection(
            title: source.isEncrypted
                ? l10n.eventSourceEncrypted
                : l10n.eventSourceEvent,
            json: source.json,
          ),
          if (decryptedJson != null)
            _JsonSection(title: l10n.eventSourceDecrypted, json: decryptedJson),
          if (failure != null) _DecryptionFailureNote(failure),
        ])
          ContentWidth(child: child),
      ],
    );
  }
}

class _EventFacts extends StatelessWidget {
  const _EventFacts(this.source);

  final EventSource source;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final local = source.timestamp.toLocal();
    final time =
        '${DateFormat('yyyy-MM-dd HH:mm:ss.SSS').format(local)} '
        '(${source.timestamp.millisecondsSinceEpoch})';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Fact(
          label: l10n.eventSourceEventId,
          value: source.eventId,
          trailing: IconButton(
            tooltip: l10n.eventSourceCopyEventId,
            icon: const Icon(Icons.copy_outlined),
            onPressed: () => unawaited(
              _copy(context, source.eventId, l10n.eventSourceEventIdCopied),
            ),
          ),
        ),
        _Fact(label: l10n.eventSourceRoomId, value: source.roomId),
        _Fact(label: l10n.eventSourceSender, value: source.sender),
        _Fact(label: l10n.eventSourceTime, value: time),
      ],
    );
  }
}

class _Fact extends StatelessWidget {
  const _Fact({required this.label, required this.value, this.trailing});

  final String label;
  final String value;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(
        label,
        style: textTheme.labelMedium?.copyWith(
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
      subtitle: SelectableText(
        value,
        style: textTheme.bodyMedium?.copyWith(
          fontFamily: AppFonts.of(context).monospace,
        ),
      ),
      trailing: trailing,
    );
  }
}

class _JsonSection extends StatelessWidget {
  const _JsonSection({required this.title, required this.json});

  final String title;
  final String json;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: textTheme.titleSmall?.copyWith(
                    color: colorScheme.primary,
                  ),
                ),
              ),
              IconButton(
                tooltip: l10n.eventSourceCopyJson,
                icon: const Icon(Icons.copy_all_outlined),
                onPressed: () =>
                    unawaited(_copy(context, json, l10n.eventSourceJsonCopied)),
              ),
            ],
          ),
          DecoratedBox(
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: SelectableText(
                json,
                style: textTheme.bodySmall?.copyWith(
                  fontFamily: AppFonts.of(context).monospace,
                  color: colorScheme.onSurface,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DecryptionFailureNote extends StatelessWidget {
  const _DecryptionFailureNote(this.failure);

  final DecryptionFailure failure;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final reason = switch (failure) {
      MissingKeyFailure(:final sessionId?) =>
        l10n.eventSourceMissingKeyOfSession(sessionId),
      MissingKeyFailure() => l10n.eventSourceMissingKey,
      WithheldKeyFailure(:final code) => l10n.eventSourceWithheld(code),
      OtherDecryptionFailure(:final kind) => switch (kind) {
        DecryptionFailureKind.unknownMessageIndex =>
          l10n.eventSourceUnknownMessageIndex,
        DecryptionFailureKind.malformedEvent => l10n.eventSourceMalformedEvent,
        DecryptionFailureKind.decryptionFailed =>
          l10n.eventSourceDecryptionFailed,
        DecryptionFailureKind.invalidPayload => l10n.eventSourceInvalidPayload,
        DecryptionFailureKind.mismatchedIdentityKeys =>
          l10n.eventSourceMismatchedIdentityKeys,
        DecryptionFailureKind.senderNotTrusted =>
          l10n.eventSourceSenderNotTrusted,
        DecryptionFailureKind.redacted => l10n.eventSourceRedacted,
        DecryptionFailureKind.unknown => l10n.eventSourceUnknownFailure,
      },
    };
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.eventSourceNotDecrypted,
            style: textTheme.titleSmall?.copyWith(color: colorScheme.error),
          ),
          const SizedBox(height: 8),
          Text(reason, style: textTheme.bodyMedium),
        ],
      ),
    );
  }
}
