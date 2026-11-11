import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/pages/chat_room/identity_warning_banner.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';

import '../../support/fake_qr_camera.dart';

const _roomId = '!room:localhost';

Map<String, Object?> _warning(String name, String kind) => {
  'userId': '@${name.toLowerCase()}:localhost',
  'displayName': name,
  'kind': kind,
};

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();

  List<Map<String, Object?>> warnings = [];

  /// Every command but the initial query, as its arguments with its name as
  /// `command`.
  final commands = <Map<String, Object?>>[];

  /// Answers the next commands in order; once it runs out, they succeed.
  final results = <NativeCommandResult>[];

  @override
  Stream<NativeEvent> get events => _events.stream;

  void emitWarnings(List<Map<String, Object?>> warnings) {
    _events.add(
      NativeEvent(
        name: 'room_identity_warnings',
        payload: {'roomId': _roomId, 'warnings': warnings},
      ),
    );
  }

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    if (name == 'room_identity_warnings') {
      return NativeCommandResult(
        ok: true,
        error: null,
        json: jsonEncode({'roomId': _roomId, 'warnings': warnings}),
        bytes: null,
      );
    }
    commands.add({'command': name, ...args});
    if (results.isNotEmpty) return results.removeAt(0);
    return NativeCommandResult(
      ok: true,
      error: null,
      json: name == 'start_user_verification' ? jsonEncode(r'$flow') : null,
      bytes: null,
    );
  }
}

Widget _app() => MaterialApp(
  locale: const Locale('en'),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: const Scaffold(body: IdentityWarningBanner(roomId: _roomId)),
);

/// The banner between a message list and a composer, as on the chat page.
Widget _chatLikeApp() => MaterialApp(
  locale: const Locale('en'),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: Scaffold(
    body: Column(
      children: [
        Expanded(child: ListView(children: const [Text('messages')])),
        const IdentityWarningBanner(roomId: _roomId),
        const TextField(),
      ],
    ),
  ),
);

Finder get _banner => find.byKey(const ValueKey('identity-warning-banner'));

Finder get _sheet => find.byKey(const ValueKey('identity-warnings-sheet'));

Color? _bannerColor(WidgetTester tester) =>
    tester.widget<Material>(_banner).color;

ColorScheme _colorScheme(WidgetTester tester) =>
    Theme.of(tester.element(_banner)).colorScheme;

void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('a verified member\'s change is a serious warning', (
    tester,
  ) async {
    native.warnings = [_warning('Bob', 'verificationViolation')];
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();

    expect(find.text('Bob\'s identity has changed'), findsOneWidget);
    expect(_bannerColor(tester), _colorScheme(tester).errorContainer);
    expect(find.widgetWithText(TextButton, 'Verify again'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Got it'), findsOneWidget);
  });

  testWidgets('an unverified member\'s change only asks to acknowledge', (
    tester,
  ) async {
    native.warnings = [_warning('Bob', 'pinViolation')];
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();

    expect(find.text('Bob\'s identity has changed'), findsOneWidget);
    expect(_bannerColor(tester), _colorScheme(tester).tertiaryContainer);
    expect(find.text('Verify again'), findsNothing);
    expect(find.widgetWithText(TextButton, 'Got it'), findsOneWidget);
  });

  testWidgets('acknowledging removes the banner', (tester) async {
    native.warnings = [_warning('Bob', 'pinViolation')];
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();

    await tester.tap(find.text('Got it'));
    await tester.pumpAndSettle();

    expect(native.commands, [
      {'command': 'acknowledge_identity_change', 'userId': '@bob:localhost'},
    ]);
    expect(_banner, findsNothing);
  });

  testWidgets('a failed acknowledgement keeps the warning and explains it', (
    tester,
  ) async {
    native.warnings = [_warning('Bob', 'pinViolation')];
    native.results.add(
      const NativeCommandResult(
        ok: false,
        error: 'store failure',
        errorCode: 'network',
        json: null,
        bytes: null,
      ),
    );
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();

    await tester.tap(find.text('Got it'));
    await tester.pumpAndSettle();

    expect(_banner, findsOneWidget);
    expect(
      find.textContaining('Could not accept the new identity'),
      findsOneWidget,
    );
    expect(find.textContaining('store failure'), findsNothing);
  });

  testWidgets('verifying again keeps the warning until it succeeds', (
    tester,
  ) async {
    QrCameraBackend.debugOverride = FakeQrCamera();
    addTearDown(() => QrCameraBackend.debugOverride = null);
    native.warnings = [_warning('Bob', 'verificationViolation')];
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();

    await tester.tap(find.text('Verify again'));
    await tester.pumpAndSettle();

    expect(native.commands, [
      {
        'command': 'start_user_verification',
        'userId': '@bob:localhost',
        'canScanQrCode': true,
      },
    ]);
    expect(find.textContaining('Verification request sent'), findsOneWidget);
    expect(_banner, findsOneWidget);

    native.emitWarnings([]);
    await tester.pumpAndSettle();
    expect(_banner, findsNothing);
  });

  testWidgets('several members collapse into one warning reviewed in a sheet', (
    tester,
  ) async {
    native.warnings = [
      _warning('Alice', 'pinViolation'),
      _warning('Bob', 'verificationViolation'),
      _warning('Carol', 'pinViolation'),
    ];
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();

    expect(find.text('3 members\' identities have changed'), findsOneWidget);
    expect(_bannerColor(tester), _colorScheme(tester).errorContainer);
    expect(find.text('Bob'), findsNothing);

    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    expect(_sheet, findsOneWidget);
    expect(find.text('Alice'), findsOneWidget);
    expect(find.text('Bob'), findsOneWidget);
    expect(find.text('Carol'), findsOneWidget);
    expect(find.text('Verify again'), findsOneWidget);
    expect(find.text('Got it'), findsNWidgets(3));

    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('identity-warning-@bob:localhost')),
        matching: find.text('Got it'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('2 members\' identities have changed'), findsNWidgets(2));
    expect(find.text('Bob'), findsNothing);
    expect(_bannerColor(tester), _colorScheme(tester).tertiaryContainer);

    native.emitWarnings([]);
    await tester.pumpAndSettle();
    expect(_sheet, findsNothing);
    expect(_banner, findsNothing);
  });

  testWidgets(
    'many members fit a small screen with the keyboard open and each stays reachable',
    (tester) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(360, 640)
        ..viewInsets = const FakeViewPadding(bottom: 280);
      addTearDown(tester.view.reset);
      native.warnings = [
        for (var index = 0; index < 20; index++)
          _warning(
            'Member$index',
            index.isEven ? 'verificationViolation' : 'pinViolation',
          ),
      ];
      await tester.pumpWidget(_chatLikeApp());
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(TextField).hitTestable(), findsOneWidget);
      expect(find.text('Review').hitTestable(), findsOneWidget);
      final bannerHeight = tester.getSize(_banner).height;

      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(tester.getBottomLeft(_sheet).dy, lessThanOrEqualTo(640 - 280));

      final lastAcknowledge = find.descendant(
        of: find.byKey(const ValueKey('identity-warning-@member19:localhost')),
        matching: find.text('Got it'),
      );
      await tester.scrollUntilVisible(
        lastAcknowledge,
        200,
        scrollable: find.descendant(
          of: _sheet,
          matching: find.byType(Scrollable),
        ),
      );
      await tester.ensureVisible(lastAcknowledge);
      await tester.pumpAndSettle();
      await tester.tap(lastAcknowledge.hitTestable());
      await tester.pumpAndSettle();
      expect(native.commands, [
        {
          'command': 'acknowledge_identity_change',
          'userId': '@member19:localhost',
        },
      ]);
      expect(tester.takeException(), isNull);

      Navigator.of(tester.element(_sheet)).pop();
      await tester.pumpAndSettle();
      expect(tester.getSize(_banner).height, bannerHeight);
    },
  );

  testWidgets('follows the lists Rust pushes for the room', (tester) async {
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();
    expect(_banner, findsNothing);

    native.emitWarnings([_warning('Bob', 'pinViolation')]);
    await tester.pumpAndSettle();
    expect(find.text('Bob\'s identity has changed'), findsOneWidget);

    native.emitWarnings([]);
    await tester.pumpAndSettle();
    expect(_banner, findsNothing);
  });
}
