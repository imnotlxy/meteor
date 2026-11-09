// The panel of a ringing call that the macOS runner keeps over every other
// window, on every space and over full-screen apps, since the system takes
// the notification of the call away after a few seconds. What it shows,
// down to its colors and words, comes from here, so that it follows the
// app's theme and language.
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/avatar.dart';

import 'call_notifications.dart';

/// What the panel of a ringing call shows.
@immutable
class CallPanelContent {
  const CallPanelContent({
    required this.call,
    required this.title,
    required this.subtitle,
    required this.initial,
    required this.avatar,
    required this.answer,
    required this.decline,
    required this.colors,
  });

  final NotifiedCall call;

  /// Who calls.
  final String title;

  /// What kind of call it is and, outside direct chats, in which room.
  final String subtitle;

  /// Stands in for the caller's picture while [avatar] is `null`.
  final String initial;

  /// The caller's picture as the media repository serves it.
  final Uint8List? avatar;

  /// The words on the buttons.
  final String answer;
  final String decline;

  /// The app's colors, which the panel takes its own from.
  final ColorScheme colors;

  @override
  bool operator ==(Object other) =>
      other is CallPanelContent &&
      other.call == call &&
      other.title == title &&
      other.subtitle == subtitle &&
      other.initial == initial &&
      identical(other.avatar, avatar) &&
      other.answer == answer &&
      other.decline == decline &&
      other.colors == colors;

  @override
  int get hashCode => Object.hash(
    call,
    title,
    subtitle,
    initial,
    identityHashCode(avatar),
    answer,
    decline,
    colors,
  );
}

/// The panel of a ringing call, one at a time.
///
/// Like the notifications, it is a convenience: nothing here throws when it
/// cannot be shown.
abstract interface class CallPanel {
  /// What the user does with its buttons, which go where those of the
  /// notifications go; set by whoever shows it.
  CallNotificationHandlers? callHandlers;

  /// Shows [content], in place of what the panel showed before.
  Future<void> show(CallPanelContent content);

  /// Takes the panel away, if it is up.
  Future<void> close();
}

/// The panel as the macOS runner draws it, on `cc.lxy.meteor/call_panel`.
class RunnerCallPanel implements CallPanel {
  RunnerCallPanel({@visibleForTesting MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('cc.lxy.meteor/call_panel') {
    _channel.setMethodCallHandler(_pressed);
  }

  final MethodChannel _channel;

  @override
  CallNotificationHandlers? callHandlers;

  Future<void> _pressed(MethodCall call) async {
    final arguments = call.arguments;
    if (arguments is! Map) return;
    final roomId = arguments['roomId'];
    final callId = arguments['callId'];
    final accountId = arguments['accountId'];
    if (roomId is! String || callId is! String || accountId is! String?) {
      return;
    }
    final pressed = (accountId: accountId, roomId: roomId, callId: callId);
    switch (call.method) {
      case 'answer':
        callHandlers?.onAnswered(pressed, null);
      case 'decline':
        callHandlers?.onDeclined(pressed);
    }
  }

  @override
  Future<void> show(CallPanelContent content) {
    final colors = content.colors;
    final (avatarBackground, avatarForeground) = avatarFallbackTones(
      colors,
      content.title,
    );
    int argb(Color color) => color.toARGB32();
    return _invoke('show', {
      'accountId': content.call.accountId,
      'roomId': content.call.roomId,
      'callId': content.call.callId,
      'title': content.title,
      'subtitle': content.subtitle,
      'initial': content.initial,
      'avatar': content.avatar,
      'answer': content.answer,
      'decline': content.decline,
      'dark': colors.brightness == Brightness.dark,
      'colors': {
        'background': argb(colors.surfaceContainerHigh),
        'outline': argb(colors.outlineVariant),
        'title': argb(colors.onSurface),
        'subtitle': argb(colors.onSurfaceVariant),
        'avatarBackground': argb(avatarBackground),
        'avatarForeground': argb(avatarForeground),
        'answerBackground': argb(colors.primary),
        'answerForeground': argb(colors.onPrimary),
        'declineBackground': argb(colors.error),
        'declineForeground': argb(colors.onError),
      },
    });
  }

  @override
  Future<void> close() => _invoke('close');

  Future<void> _invoke(String method, [Object? arguments]) async {
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } on MissingPluginException {
      // A runner without the channel, as under `flutter test`.
    } on PlatformException {
      // The app's own view of the call is still there.
    }
  }
}
