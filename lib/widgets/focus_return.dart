import 'package:flutter/widgets.dart';

/// Hands focus back to the field in [child] that held it before [busy]
/// disabled it, once [busy] ends.
///
/// A disabled text field drops its focus to the enclosing scope and does not
/// take it back when enabled again, and submitting with the keyboard's done
/// action unfocuses the field even before that. A failed submission would
/// otherwise leave the keyboard user nowhere to type the correction.
class FocusReturn extends StatefulWidget {
  const FocusReturn({super.key, required this.busy, required this.child});

  final bool busy;
  final Widget child;

  @override
  State<FocusReturn> createState() => _FocusReturnState();
}

class _FocusReturnState extends State<FocusReturn> {
  final _region = FocusNode(
    debugLabel: 'FocusReturn',
    canRequestFocus: false,
    skipTraversal: true,
  );
  FocusNode? _lastFocusedInside;
  FocusNode? _heldBeforeBusy;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_noteFocus);
  }

  void _noteFocus() {
    final focused = FocusManager.instance.primaryFocus;
    if (focused != null && focused.ancestors.contains(_region)) {
      _lastFocusedInside = focused;
    } else if (_lastFocusedInside case final last? when !_isUnclaimed(last)) {
      _lastFocusedInside = null;
    }
  }

  @override
  void didUpdateWidget(FocusReturn oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.busy && !oldWidget.busy) {
      _heldBeforeBusy = _lastFocusedInside;
    } else if (!widget.busy && oldWidget.busy) {
      final node = _heldBeforeBusy;
      _heldBeforeBusy = null;
      if (node != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _giveBack(node));
      }
    }
  }

  /// Whether focus is still on [node] or merely fell back from it to its
  /// scope; if the user moved it somewhere on purpose, that choice stands.
  bool _isUnclaimed(FocusNode node) {
    final focused = FocusManager.instance.primaryFocus;
    return focused == null ||
        identical(focused, node) ||
        identical(focused, node.enclosingScope);
  }

  void _giveBack(FocusNode node) {
    if (!mounted ||
        widget.busy ||
        node.context == null ||
        !_isUnclaimed(node)) {
      return;
    }
    node.requestFocus();
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_noteFocus);
    _region.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      Focus(focusNode: _region, child: widget.child);
}
