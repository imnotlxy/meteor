import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:meteor/models/shared_content.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/formatting/formatted_text.dart';

/// The room a share's files were sent to, where its chat page takes them.
typedef SharedFilesDelivery = ({
  String? accountId,
  String roomId,
  SharedContent content,
});

/// Holds what other apps share with Meteor until the user picks a room for
/// it, and until its files are sent or dropped.
///
/// The platform runner hands shares over on the `cc.lxy.meteor/shared_content`
/// channel: all that arrived before Dart listened, or were still unfinished
/// when the app was torn down, as the answer to `listen`, the latest last,
/// and later ones with `receive`. Every share is reported back with `finish`
/// once it is sent or dropped, which deletes the runner's copies of its
/// files. A share replaced by a newer one before the user picked a room is
/// dropped.
class IncomingShares {
  static const _platformChannel = MethodChannel('cc.lxy.meteor/shared_content');

  static final IncomingShares instance = IncomingShares();

  IncomingShares({
    this.channel = _platformChannel,
    Future<void> Function(String roomId, String text)? appendToComposer,
  }) : _appendToComposer = appendToComposer ?? _appendToDraft;

  final MethodChannel channel;
  final Future<void> Function(String roomId, String text) _appendToComposer;
  final _pending = ValueNotifier<SharedContent?>(null);
  final _delivered = ValueNotifier<SharedFilesDelivery?>(null);
  bool _runnerFinishes = true;

  /// The share waiting for the user to pick a room, whatever account is
  /// signed in, or whether any is.
  ValueListenable<SharedContent?> get pending => _pending;

  /// Files waiting for the chat page of the room they were sent to.
  ValueListenable<SharedFilesDelivery?> get delivered => _delivered;

  static Future<void> _appendToDraft(String roomId, String text) =>
      ComposerDraftRegistry.instance.appendToMessage(
        roomId,
        null,
        composerDraftOf(FormattedText(text)),
      );

  Future<void> listen() async {
    channel.setMethodCallHandler(_handleCall);
    final List<Object?>? waiting;
    try {
      waiting = await channel.invokeListMethod<Object?>('listen');
    } on MissingPluginException {
      _runnerFinishes = false;
      return;
    }
    for (final share in waiting ?? const <Object?>[]) {
      if (share is Map) {
        receive(SharedContent.fromMap(share));
      }
    }
  }

  Future<void> _handleCall(MethodCall call) async {
    if (call.method == 'receive' && call.arguments is Map) {
      receive(SharedContent.fromMap(call.arguments as Map<Object?, Object?>));
    }
  }

  @visibleForTesting
  void receive(SharedContent content) {
    final replaced = _pending.value;
    if (replaced?.id == content.id) {
      return;
    }
    _pending.value = content;
    if (replaced != null) {
      unawaited(finish(replaced));
    }
  }

  /// Sends [content], the pending share, to [roomId] of [accountId], which
  /// the user picked: its text goes into the room's composer, to be edited
  /// before it is sent, and its files wait in [delivered] until the room's
  /// chat page takes them.
  Future<void> deliver(
    SharedContent content, {
    required String? accountId,
    required String roomId,
  }) async {
    if (_pending.value?.id == content.id) {
      _pending.value = null;
    }
    final text = content.text?.trim();
    if (text != null && text.isNotEmpty) {
      await _appendToComposer(roomId, text);
    }
    if (content.files.isEmpty) {
      await finish(content);
      return;
    }
    final replaced = _delivered.value;
    _delivered.value = (accountId: accountId, roomId: roomId, content: content);
    if (replaced != null) {
      await finish(replaced.content);
    }
  }

  /// The files delivered to [roomId] of [accountId], left where they are.
  SharedContent? peekDelivered({
    required String? accountId,
    required String roomId,
  }) {
    final delivery = _delivered.value;
    if (delivery == null ||
        delivery.roomId != roomId ||
        delivery.accountId != accountId) {
      return null;
    }
    return delivery.content;
  }

  /// The files delivered to [roomId] of [accountId], which the caller then
  /// owns and has to [finish].
  SharedContent? takeDelivered({
    required String? accountId,
    required String roomId,
  }) {
    final content = peekDelivered(accountId: accountId, roomId: roomId);
    if (content != null) {
      _delivered.value = null;
    }
    return content;
  }

  /// Drops the pending share, sending nothing.
  Future<void> discard() async {
    final content = _pending.value;
    if (content == null) {
      return;
    }
    _pending.value = null;
    await finish(content);
  }

  /// Lets the runner delete the copies of [content]'s files, once they are
  /// sent or dropped.
  Future<void> finish(SharedContent content) async {
    if (!_runnerFinishes) {
      return;
    }
    try {
      await channel.invokeMethod<void>('finish', content.id);
    } on MissingPluginException {
      _runnerFinishes = false;
    }
  }
}
