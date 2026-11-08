// What of calls stays over every page: a ringing call, as a page of its own
// on phones and a dialog in larger windows, and the bar back to the call
// this device is in on pages that keep no place for it. Sits above the
// navigator, so that it shows whichever page is open.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';

import 'call_mini_bar.dart';
import 'call_page.dart';
import 'call_scope.dart';
import 'incoming_call.dart';

class CallLayer extends StatefulWidget {
  const CallLayer({
    super.key,
    required this.center,
    required this.navigatorKey,
    this.pageDepth,
    required this.child,
  });

  /// `null` while nobody is signed in.
  final CallCenter? center;
  final GlobalKey<NavigatorState> navigatorKey;

  /// How many pages the navigator has open. The first page, the room list,
  /// keeps a place for the call bar itself; over other pages the layer shows
  /// the bar at the bottom. Without it, the layer always does.
  final ValueListenable<int>? pageDepth;
  final Widget child;

  @override
  State<CallLayer> createState() => _CallLayerState();
}

class _CallLayerState extends State<CallLayer> {
  final _placement = CallScreenPlacement();
  StreamSubscription<void>? _screenRequests;

  @override
  void initState() {
    super.initState();
    _followScreenRequests();
  }

  @override
  void didUpdateWidget(CallLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.center != widget.center) _followScreenRequests();
  }

  @override
  void dispose() {
    unawaited(_screenRequests?.cancel());
    super.dispose();
  }

  void _followScreenRequests() {
    unawaited(_screenRequests?.cancel());
    _screenRequests = widget.center?.screenRequests.listen(
      (_) => WidgetsBinding.instance.addPostFrameCallback(
        (_) => _showCallScreen(),
      ),
    );
  }

  void _showCallScreen() {
    final center = widget.center;
    final navigator = _placement.navigator ?? widget.navigatorKey.currentState;
    if (center == null ||
        navigator == null ||
        center.active == null ||
        center.screenShown) {
      return;
    }
    center.screenShown = true;
    unawaited(navigator.push(CallPage.route()));
  }

  Future<void> _answer(IncomingCall call) async {
    final center = widget.center;
    if (center == null) return;
    final answering = center.answer(call);
    _showCallScreen();
    await answering;
  }

  @override
  Widget build(BuildContext context) {
    final center = widget.center;
    if (center == null) return widget.child;
    return CallScope(
      center: center,
      showCallScreen: _showCallScreen,
      placement: _placement,
      child: ListenableBuilder(
        listenable: Listenable.merge([center, ?widget.pageDepth]),
        builder: (context, child) {
          final ringing = center.ringing.firstOrNull;
          final active = center.active;
          final platform = Theme.of(context).platform;
          final pageDepth = widget.pageDepth?.value;
          final showsBar =
              active != null &&
              !center.screenShown &&
              (pageDepth == null || pageDepth > 1) &&
              MediaQuery.viewInsetsOf(context).bottom == 0;
          return CallbackShortcuts(
            bindings: {
              if (ringing != null) ...{
                primaryShortcut(
                  LogicalKeyboardKey.keyA,
                  platform,
                  shift: true,
                ): () =>
                    unawaited(_answer(ringing)),
                primaryShortcut(
                  LogicalKeyboardKey.keyD,
                  platform,
                  shift: true,
                ): () =>
                    unawaited(_declineQuietly(center, ringing)),
              },
            },
            child: Stack(
              children: [
                Column(
                  children: [
                    Expanded(
                      child: showsBar
                          ? MediaQuery.removePadding(
                              context: context,
                              removeBottom: true,
                              child: child!,
                            )
                          : child!,
                    ),
                    if (showsBar)
                      ColoredBox(
                        color: Theme.of(context).colorScheme.surface,
                        child: SafeArea(
                          top: false,
                          minimum: const EdgeInsets.only(top: 8),
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                            child: CallMiniBar(
                              call: active,
                              center: center,
                              onOpen: _showCallScreen,
                              tooltips: false,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                if (ringing != null)
                  Positioned.fill(
                    child: IncomingCallView(
                      key: ValueKey(ringing.eventId),
                      call: ringing,
                      directory: center.directory,
                      fullPage:
                          MediaQuery.widthOf(context) < kMediumWidthBreakpoint,
                      onAnswer: () => unawaited(_answer(ringing)),
                      onDecline: () => center.decline(ringing),
                    ),
                  ),
              ],
            ),
          );
        },
        child: widget.child,
      ),
    );
  }

  /// A shortcut has no button of its own to show a failure on; the call it
  /// stands for keeps ringing, which tells the user.
  Future<void> _declineQuietly(CallCenter center, IncomingCall call) async {
    try {
      await center.decline(call);
    } on Exception {
      return;
    }
  }
}
