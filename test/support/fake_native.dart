import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:meteor/services/native/meteor_native.dart';

/// Computes a command's answer from its arguments when the command arrives.
typedef FakeAnswer = FutureOr<Object?> Function(Map<String, Object?> args);

/// A command [FakeNative] received.
typedef FakeCommand = ({
  String name,
  Map<String, Object?> args,
  Uint8List? payload,
  String? accountId,
});

/// Stands in for Rust in tests: answers commands from [responses], holds them
/// back at [gates], records them in [commands] and delivers [emit]ted events.
class FakeNative extends MeteorNative {
  /// Commands without a response succeed with no value, or fail when
  /// [failUnanswered] is set; [logsOut] makes `logout` emit `logged_out`.
  FakeNative({
    Map<String, Object?> responses = const {},
    this.failUnanswered = false,
    this.logsOut = false,
  }) : responses = {...responses},
       super.forTesting();

  /// By command name: a JSON-encodable value, a [FakeAnswer], or a
  /// [NativeCommandResult] returned as is.
  final Map<String, Object?> responses;

  /// Holds back the named command until completed; it is answered after.
  final Map<String, Completer<void>> gates = {};

  final List<FakeCommand> commands = [];

  final bool failUnanswered;
  final bool logsOut;

  static const ok = NativeCommandResult(
    ok: true,
    error: null,
    json: null,
    bytes: null,
  );

  static const notFaked = NativeCommandResult(
    ok: false,
    error: 'not faked',
    json: null,
    bytes: null,
  );

  /// Delivers an event the way Rust does, for [accountId] or the whole app.
  void emit(String name, [Object? payload, String? accountId]) =>
      dispatch([1, name, jsonEncode(payload), accountId]);

  List<String> get commandNames => [for (final c in commands) c.name];

  List<Map<String, Object?>> argsOf(String name) => [
    for (final c in commands)
      if (c.name == name) c.args,
  ];

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) {
    commands.add((
      name: name,
      args: args,
      payload: payload,
      accountId: accountId,
    ));
    return onCommand(name, args, payload);
  }

  /// Override to answer some commands by hand; call `super` for the rest.
  Future<NativeCommandResult> onCommand(
    String name,
    Map<String, Object?> args,
    Uint8List? payload,
  ) async {
    await gates[name]?.future;
    if (logsOut && name == 'logout') emit('logged_out');
    return answer(name, args);
  }

  /// The result [responses] give for [name] with [args].
  Future<NativeCommandResult> answer(
    String name,
    Map<String, Object?> args,
  ) async {
    if (!responses.containsKey(name)) return failUnanswered ? notFaked : ok;
    var value = responses[name];
    if (value is FakeAnswer) value = await value(args);
    return switch (value) {
      NativeCommandResult() => value,
      null => ok,
      _ => NativeCommandResult(
        ok: true,
        error: null,
        json: jsonEncode(value),
        bytes: null,
      ),
    };
  }
}

/// Answers for the commands every open chat room issues besides its
/// timeline: no knock requests, joined, nothing pinned, no identity
/// warnings and nobody typing.
final Map<String, Object?> chatRoomResponses = {
  'knock_requests': (Map<String, Object?> args) => {
    'roomId': args['roomId'],
    'requests': <Object>[],
  },
  'own_membership': (Map<String, Object?> args) => {
    'roomId': args['roomId'],
    'membership': 'joined',
  },
  'room_unread_mentions': <String>[],
  'search_index_coverage': (Map<String, Object?> args) => {
    'historyComplete': false,
    'backfilling': false,
  },
  'room_details': (Map<String, Object?> args) => {
    'id': args['roomId'],
    'name': 'Room',
    'isEncrypted': false,
    'isDirect': false,
    'joinedMembersCount': 2,
    'notificationMode': 'allMessages',
    'profilePermissions': {
      'canEditName': false,
      'canEditTopic': false,
      'canEditAvatar': false,
    },
  },
  'pinned_messages': (Map<String, Object?> args) => {
    'roomId': args['roomId'],
    'canPin': false,
    'isLoading': false,
    'messages': <Object>[],
  },
  'room_identity_warnings': (Map<String, Object?> args) => {
    'roomId': args['roomId'],
    'warnings': <Object>[],
  },
  'typing_users': (Map<String, Object?> args) => {
    'roomId': args['roomId'],
    'users': <Object>[],
  },
};
