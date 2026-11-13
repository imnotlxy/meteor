import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/motion_presence.dart';
import 'package:meteor/widgets/route_on_top.dart';
import 'package:meteor_files/meteor_files.dart';

/// Receives files dragged from other apps onto [child], highlighting it while
/// a drag hovers. Only regions that are actually painted on the topmost route
/// react, so neither a dialog above the page nor a pane hidden by [Offstage]
/// takes the drop, and each drop goes to one region at most.
class AttachmentDropRegion extends StatefulWidget {
  final bool enabled;
  final ValueChanged<TransferredFiles> onDrop;
  final Widget child;

  /// The drag events to follow; [AttachmentTransfer.drags] by default.
  final Stream<AttachmentDragEvent>? drags;

  const AttachmentDropRegion({
    super.key,
    required this.enabled,
    required this.onDrop,
    required this.child,
    this.drags,
  });

  @override
  State<AttachmentDropRegion> createState() => _AttachmentDropRegionState();
}

class _AttachmentDropRegionState extends State<AttachmentDropRegion> {
  /// Drops already taken by a region; every region sees every drop.
  static final Expando<bool> _takenDrops = Expando();

  StreamSubscription<AttachmentDragEvent>? _subscription;
  bool _isHovered = false;

  @override
  void initState() {
    super.initState();
    _subscribe();
  }

  @override
  void didUpdateWidget(AttachmentDropRegion oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.drags != widget.drags) {
      _subscription?.cancel();
      _subscribe();
    }
    if (!widget.enabled) {
      _isHovered = false;
    }
  }

  void _subscribe() {
    final drags =
        widget.drags ??
        (AttachmentTransfer.instance.supportsDrops
            ? AttachmentTransfer.instance.drags
            : null);
    _subscription = drags?.listen(_onDragEvent);
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  bool _contains(Offset globalPosition) {
    if (!widget.enabled || !isRouteOnTop(context)) {
      return false;
    }
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !_isPainted(box)) {
      return false;
    }
    return (Offset.zero & box.size).contains(box.globalToLocal(globalPosition));
  }

  /// Offstage and fully transparent ancestors keep their children laid out
  /// at full size but do not paint them.
  static bool _isPainted(RenderObject renderObject) {
    var child = renderObject;
    for (var parent = child.parent; parent != null; parent = parent.parent) {
      if (!parent.paintsChild(child)) {
        return false;
      }
      child = parent;
    }
    return true;
  }

  void _onDragEvent(AttachmentDragEvent event) {
    if (!mounted) {
      return;
    }
    final isHovered = switch (event) {
      AttachmentDragOver(:final position) => _contains(position),
      AttachmentDragLeave() || AttachmentDrop() => false,
    };
    if (isHovered != _isHovered) {
      setState(() => _isHovered = isHovered);
    }
    if (event case AttachmentDrop(:final position, :final files)
        when _takenDrops[event] == null && _contains(position)) {
      _takenDrops[event] = true;
      widget.onDrop(files);
    }
  }

  @override
  Widget build(BuildContext context) {
    final motion = Motion.of(context);
    return Stack(
      children: [
        widget.child,
        Positioned.fill(
          // Only the opacity moves: a drag that slips out over an edge and
          // back turns the fade around where it is, instead of blinking. A
          // decelerating curve would put most of so short a fade into its
          // first frame, where it reads as no fade at all.
          child: MotionPresence(
            enter: motion.short2,
            exit: motion.short2,
            enterCurve: Motion.inPlace,
            exitCurve: Motion.inPlace,
            hiddenScale: 1,
            child: _isHovered ? const _DropHighlight() : null,
          ),
        ),
      ],
    );
  }
}

class _DropHighlight extends StatelessWidget {
  const _DropHighlight();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return IgnorePointer(
      child: Container(
        margin: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: colorScheme.primaryContainer.withValues(alpha: 0.85),
          border: Border.all(color: colorScheme.primary, width: 2),
          borderRadius: BorderRadius.circular(16),
        ),
        alignment: Alignment.center,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.file_upload_outlined,
              size: 48,
              color: colorScheme.onPrimaryContainer,
            ),
            const SizedBox(height: 12),
            Text(
              context.l10n.attachmentDropHint,
              style: Theme.of(context).textTheme.titleMedium
                  ?.copyWith(color: colorScheme.onPrimaryContainer),
            ),
          ],
        ),
      ),
    );
  }
}
