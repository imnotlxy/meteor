import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/knock_requests.dart';
import 'package:meteor/pages/knock_requests/knock_requests_controller.dart';
import 'package:meteor/pages/knock_requests/knock_requests_page.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/services/account_scope.dart';

/// Announces new requests to join below the room header to the members who
/// may answer them. Dismissing it marks the requests as seen, as opening the
/// list does; requests that arrive later bring it back.
class KnockRequestsBanner extends StatefulWidget {
  final String roomId;

  @visibleForTesting
  final KnockRequestsSource? source;

  const KnockRequestsBanner({super.key, required this.roomId, this.source});

  @override
  State<KnockRequestsBanner> createState() => _KnockRequestsBannerState();
}

class _KnockRequestsBannerState extends State<KnockRequestsBanner> {
  late final KnockRequestsController _controller = KnockRequestsController(
    widget.roomId,
    source: widget.source ?? KnockRequestsSource.of(context.account.hub),
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _view() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (context) =>
            KnockRequestsPage(roomId: widget.roomId, source: widget.source),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final unseen = _controller.unseen;
        if (unseen.isEmpty) {
          return const MotionReveal(child: null);
        }
        final l10n = context.l10n;
        final colorScheme = Theme.of(context).colorScheme;
        final textTheme = Theme.of(context).textTheme;
        final first = unseen.first;
        return MotionReveal(
          child: Material(
            color: colorScheme.secondaryContainer,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
              child: Row(
                children: [
                  Avatar(
                    name: first.name,
                    avatarUrl: first.avatarUrl,
                    radius: 16,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      unseen.length == 1
                          ? l10n.knockRequestsBannerOne(first.name)
                          : l10n.knockRequestsBannerMany(unseen.length),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodyMedium?.copyWith(
                        color: colorScheme.onSecondaryContainer,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: _view,
                    child: Text(l10n.knockRequestsView),
                  ),
                  IconButton(
                    tooltip: l10n.knockRequestsDismiss,
                    color: colorScheme.onSecondaryContainer,
                    icon: const Icon(Icons.close),
                    onPressed: () => _controller.markSeen(unseen),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
