import 'package:material_ui/material_ui.dart';

/// A region of the chat page, built again only for what it shows.
///
/// The page's parts each tell when something of theirs changed. A region
/// hears all of them through [parts], as they change each other, and then
/// looks at [shows], everything of the parts it puts on screen: only when
/// that differs from what it built with does it build again. A region whose
/// part holds more than [shows] can tell apart, like the text being typed,
/// names it in [follows] and builds again whenever that part tells.
///
/// [child] is what the region wraps, which stays as it is when the region
/// builds again.
class ChatRoomRegion extends StatefulWidget {
  const ChatRoomRegion({
    required this.parts,
    required this.builder,
    this.shows,
    this.follows,
    this.child,
    super.key,
  });

  final Listenable parts;
  final Object? Function()? shows;
  final Listenable? follows;
  final TransitionBuilder builder;
  final Widget? child;

  @override
  State<ChatRoomRegion> createState() => _ChatRoomRegionState();
}

class _ChatRoomRegionState extends State<ChatRoomRegion> {
  Object? _shown;

  @override
  void initState() {
    super.initState();
    widget.parts.addListener(_onPartChanged);
    widget.follows?.addListener(_rebuild);
  }

  @override
  void didUpdateWidget(ChatRoomRegion oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.parts, widget.parts)) {
      oldWidget.parts.removeListener(_onPartChanged);
      widget.parts.addListener(_onPartChanged);
    }
    if (!identical(oldWidget.follows, widget.follows)) {
      oldWidget.follows?.removeListener(_rebuild);
      widget.follows?.addListener(_rebuild);
    }
  }

  @override
  void dispose() {
    widget.parts.removeListener(_onPartChanged);
    widget.follows?.removeListener(_rebuild);
    super.dispose();
  }

  void _onPartChanged() {
    if (widget.shows?.call() != _shown) {
      _rebuild();
    }
  }

  void _rebuild() => setState(() {});

  @override
  Widget build(BuildContext context) {
    _shown = widget.shows?.call();
    return widget.builder(context, widget.child);
  }
}
