import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/pages/user_profile_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

const _bobId = '@bob:localhost';

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();

  String status = 'verified';
  int statusRequests = 0;

  /// Holds back the answers to the next status queries in order, each with
  /// the status as it was when it was queried.
  final statusAnswers = <Completer<void>>[];

  @override
  Stream<NativeEvent> get events => _events.stream;

  void emit(String name, Object? payload) =>
      _events.add(NativeEvent(name: name, payload: payload));

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    switch (name) {
      case 'user_verification_status':
        statusRequests++;
        final answer = jsonEncode({'userId': _bobId, 'status': status});
        if (statusAnswers.isNotEmpty) {
          await statusAnswers.removeAt(0).future;
        }
        return NativeCommandResult(
          ok: true,
          error: null,
          json: answer,
          bytes: null,
        );
      case 'ignored_users':
        return const NativeCommandResult(
          ok: true,
          error: null,
          json: '[]',
          bytes: null,
        );
      default:
        return const NativeCommandResult(
          ok: false,
          error: 'not faked',
          json: null,
          bytes: null,
        );
    }
  }
}

Widget _app() => const MaterialApp(
  locale: Locale('en'),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: UserProfilePage(userId: _bobId, displayName: 'Bob'),
);

Finder get _verifiedMark => find.byIcon(Icons.verified_rounded);

Finder get _changedNotice => find.text('Bob\'s identity has changed');

void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('follows identity changes of the user', (tester) async {
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();
    expect(_verifiedMark, findsWidgets);
    expect(_changedNotice, findsNothing);

    native.status = 'verificationViolation';
    native.emit('user_identities_changed', {
      'userIds': [_bobId],
      'ownIdentityChanged': false,
    });
    await tester.pumpAndSettle();
    expect(_verifiedMark, findsNothing);
    expect(_changedNotice, findsOneWidget);

    // Accepted elsewhere, e.g. from the chat banner.
    native.status = 'unverified';
    native.emit('user_identities_changed', {
      'userIds': [_bobId],
      'ownIdentityChanged': false,
    });
    await tester.pumpAndSettle();
    expect(_changedNotice, findsNothing);
  });

  testWidgets('ignores identity changes of other users', (tester) async {
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();
    final requests = native.statusRequests;

    native.emit('user_identities_changed', {
      'userIds': ['@carol:localhost'],
      'ownIdentityChanged': false,
    });
    await tester.pumpAndSettle();
    expect(native.statusRequests, requests);
  });

  testWidgets('an older status answering last does not win', (tester) async {
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();

    final older = Completer<void>();
    final newer = Completer<void>();
    native.statusAnswers.addAll([older, newer]);
    native.status = 'verificationViolation';
    native.emit('user_identities_changed', {
      'userIds': [_bobId],
      'ownIdentityChanged': false,
    });
    await tester.pump();
    native.status = 'unverified';
    native.emit('user_identities_changed', {
      'userIds': <String>[],
      'ownIdentityChanged': true,
    });
    await tester.pump();

    newer.complete();
    await tester.pumpAndSettle();
    older.complete();
    await tester.pumpAndSettle();
    expect(_changedNotice, findsNothing);
    expect(_verifiedMark, findsNothing);
  });
}
