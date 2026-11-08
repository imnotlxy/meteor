// Rebuilds a part of the call screen only when what it shows of the call's
// media changed. The media's state changes with every speaker change and
// track event, and most parts of the screen show little of it.
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/call/call_media_controller.dart';

/// Builds with [select] of the media's state, again only once that is no
/// longer `==` to what it built with.
class CallMediaSelect<T> extends StatefulWidget {
  const CallMediaSelect({
    super.key,
    required this.media,
    required this.select,
    required this.builder,
  });

  final ValueListenable<CallMediaState> media;
  final T Function(CallMediaState state) select;
  final Widget Function(BuildContext context, T selected) builder;

  @override
  State<CallMediaSelect<T>> createState() => _CallMediaSelectState<T>();
}

class _CallMediaSelectState<T> extends State<CallMediaSelect<T>> {
  late T _selected;

  @override
  void initState() {
    super.initState();
    _selected = widget.select(widget.media.value);
    widget.media.addListener(_onChange);
  }

  @override
  void didUpdateWidget(covariant CallMediaSelect<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.media != widget.media) {
      oldWidget.media.removeListener(_onChange);
      widget.media.addListener(_onChange);
    }
    _selected = widget.select(widget.media.value);
  }

  @override
  void dispose() {
    widget.media.removeListener(_onChange);
    super.dispose();
  }

  void _onChange() {
    final selected = widget.select(widget.media.value);
    if (selected == _selected) return;
    setState(() => _selected = selected);
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _selected);
}

/// A media state that never changes, for showing one moment of a call.
class FixedCallMedia implements ValueListenable<CallMediaState> {
  const FixedCallMedia(this.value);

  @override
  final CallMediaState value;

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}
}
