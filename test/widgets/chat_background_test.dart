import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/chat_background.dart';
import 'package:meteor/pages/chat_background_page.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/chat_backgrounds.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/widgets/chat_background.dart';
import 'package:meteor/widgets/display_sized_image.dart';

const _room = '!room:example.org';
const _otherRoom = '!other:example.org';
const _gradient = PresetChatBackground(ChatBackgroundPreset.primaryToTertiary);
const _solid = PresetChatBackground(ChatBackgroundPreset.secondary);

final _store = ChatBackgroundStore.instance;

class _FakePicker extends ImagePicker {
  _FakePicker(this.path, {this.returnsWhen});

  final String path;

  /// Keeps the picker open until it completes.
  final Future<void>? returnsWhen;

  @override
  Future<XFile?> pickImage({
    required ImageSource source,
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
    bool requestFullMetadata = true,
  }) async {
    await returnsWhen;
    return XFile(path);
  }
}

ThemeData _theme(Brightness brightness) => buildAppTheme(
  colorScheme: ColorScheme.fromSeed(
    seedColor: AppAccentColor.blue.seedColor,
    brightness: brightness,
  ),
);

Widget _app(Widget child, {Brightness brightness = Brightness.light}) =>
    MaterialApp(
      theme: _theme(brightness),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: child,
    );

Future<Uint8List> _png() async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(const Color(0xFFFF0000), BlendMode.src);
  final image = await recorder.endRecording().toImage(4, 4);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return bytes!.buffer.asUint8List();
}

/// A PNG with intact headers and a sound length, but noise for image data.
Future<Uint8List> _pngWithBrokenPixels() async {
  final bytes = Uint8List.fromList(await _png());
  final data = ByteData.sublistView(bytes);
  var offset = 8;
  while (true) {
    final length = data.getUint32(offset);
    final type = String.fromCharCodes(bytes, offset + 4, offset + 8);
    if (type == 'IDAT') {
      bytes.fillRange(offset + 8, offset + 8 + length, 0xFF);
      return bytes;
    }
    offset += 12 + length;
  }
}

Finder get _scrimSlider => find.byKey(const ValueKey('chat-background-scrim'));

Finder _tile(String id) => find.byKey(ValueKey('chat-background-$id'));

Finder _selectionMarkOf(Finder tile) =>
    find.descendant(of: tile, matching: find.byIcon(Icons.check_circle));

double _contrast(Color a, Color b) {
  final (lighter, darker) = a.computeLuminance() > b.computeLuminance()
      ? (a, b)
      : (b, a);
  return (lighter.computeLuminance() + 0.05) /
      (darker.computeLuminance() + 0.05);
}

/// Runs what [target] starts outside the fake clock, as it reads and writes
/// real files.
Future<void> tapAndWait(
  WidgetTester tester,
  Finder target, {
  required FutureOr<bool> Function() until,
}) async {
  await tester.runAsync(() async {
    await tester.tap(target);
    while (!await until()) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  });
  await tester.pump();
}

void main() {
  late Directory root;
  late String accountDir;

  Future<void> load(String directory) => _store.reload(
    directory: () async {
      Directory(directory).createSync(recursive: true);
      return directory;
    },
  );

  Map<String, Object?> savedSettings() =>
      jsonDecode(File('$accountDir/settings.json').readAsStringSync())
          as Map<String, Object?>;

  Map<String, Object?> savedRooms() =>
      savedSettings()['rooms']! as Map<String, Object?>;

  setUp(() async {
    root = Directory.systemTemp.createTempSync('chat-background');
    accountDir = '${root.path}/account';
    await load(accountDir);
  });

  tearDown(() {
    _store
      ..beforeWrite = null
      ..clear();
    root.deleteSync(recursive: true);
  });

  group('the settings page', () {
    testWidgets('offers no background, presets and an image', (tester) async {
      await tester.pumpWidget(_app(const ChatBackgroundPage()));

      expect(_tile('none'), findsOneWidget);
      expect(_tile('image'), findsOneWidget);
      expect(_tile('account'), findsNothing);
      for (final preset in ChatBackgroundPreset.values) {
        await tester.scrollUntilVisible(_tile(preset.id), 100);
        expect(_tile(preset.id), findsOneWidget);
      }
    });

    testWidgets('marks and stores the account background', (tester) async {
      await tester.pumpWidget(_app(const ChatBackgroundPage()));
      expect(_selectionMarkOf(_tile('none')), findsOneWidget);

      await tapAndWait(
        tester,
        _tile('secondary'),
        until: () => File('$accountDir/settings.json').existsSync(),
      );

      expect(_selectionMarkOf(_tile('secondary')), findsOneWidget);
      expect(_selectionMarkOf(_tile('none')), findsNothing);
      expect(_store.backgroundOf(_room), _solid);
      expect(savedSettings()['account'], _solid.toJson());
    });

    testWidgets('sets a room apart and lets it follow the account again', (
      tester,
    ) async {
      await tester.runAsync(() => _store.setAccountBackground(_solid));
      await tester.pumpWidget(_app(const ChatBackgroundPage(roomId: _room)));
      expect(_selectionMarkOf(_tile('account')), findsOneWidget);

      await tapAndWait(
        tester,
        _tile('none'),
        until: () => savedRooms().containsKey(_room),
      );

      expect(_store.backgroundOf(_room), const PlainChatBackground());
      expect(_store.backgroundOf(_otherRoom), _solid);
      expect(_store.accountBackground, _solid);
      expect(_selectionMarkOf(_tile('none')), findsOneWidget);

      await tapAndWait(
        tester,
        _tile('account'),
        until: () => !savedRooms().containsKey(_room),
      );

      expect(_store.roomOverride(_room), isNull);
      expect(_store.backgroundOf(_room), _solid);
      expect(_selectionMarkOf(_tile('account')), findsOneWidget);
    });

    testWidgets('copies a chosen image into the account', (tester) async {
      final original = File('${root.path}/original.png');
      await tester.runAsync(() async {
        original.writeAsBytesSync(await _png());
      });
      await tester.pumpWidget(
        _app(ChatBackgroundPage(imagePicker: _FakePicker(original.path))),
      );

      await tapAndWait(
        tester,
        _tile('image'),
        until: () =>
            _store.accountBackground is ImageChatBackground &&
            File('$accountDir/settings.json').existsSync(),
      );

      final background = _store.accountBackground as ImageChatBackground;
      original.deleteSync();
      expect(File(_store.imagePath(background)!).existsSync(), isTrue);
      expect(_selectionMarkOf(_tile('image')), findsOneWidget);
    });

    testWidgets('explains an image that cannot be shown', (tester) async {
      final original = File('${root.path}/not-an-image.png')
        ..writeAsStringSync('text');
      await tester.pumpWidget(
        _app(ChatBackgroundPage(imagePicker: _FakePicker(original.path))),
      );

      await tapAndWait(
        tester,
        _tile('image'),
        until: () async {
          await tester.pump();
          return find.byType(SnackBar).evaluate().isNotEmpty;
        },
      );

      expect(_store.accountBackground, const PlainChatBackground());
      expect(
        Directory(accountDir).listSync().whereType<File>(),
        isEmpty,
        reason: 'the rejected copy must not stay behind',
      );
    });

    testWidgets('turns down an image whose data is broken behind its header', (
      tester,
    ) async {
      final original = File('${root.path}/broken.png');
      await tester.runAsync(() async {
        original.writeAsBytesSync(await _pngWithBrokenPixels());
        await _store.setAccountBackground(_gradient);
      });
      await tester.pumpWidget(
        _app(ChatBackgroundPage(imagePicker: _FakePicker(original.path))),
      );

      await tapAndWait(
        tester,
        _tile('image'),
        until: () async {
          await tester.pump();
          return find.byType(SnackBar).evaluate().isNotEmpty ||
              _store.accountBackground != _gradient;
        },
      );

      expect(_store.accountBackground, _gradient);
      expect(Directory(accountDir).listSync().map((entry) => entry.path), [
        '$accountDir/settings.json',
      ], reason: 'the rejected copy must not stay behind');
    });

    testWidgets('drops a pick whose account ended while the picker was open', (
      tester,
    ) async {
      final original = File('${root.path}/original.png');
      final nextAccount = '${root.path}/next-account';
      final pickerReturns = Completer<void>();
      await tester.runAsync(() async {
        original.writeAsBytesSync(await _png());
      });
      await tester.pumpWidget(
        _app(
          ChatBackgroundPage(
            roomId: _room,
            imagePicker: _FakePicker(
              original.path,
              returnsWhen: pickerReturns.future,
            ),
          ),
        ),
      );

      await tester.tap(_tile('image'));
      await tester.runAsync(() async {
        AccountSession.end();
        _store.clear();
        await load(nextAccount);
        pickerReturns.complete();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump();

      expect(_store.roomOverride(_room), isNull);
      expect(Directory(nextAccount).listSync(), isEmpty);
      expect(Directory(accountDir).listSync(), isEmpty);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('drops a pick whose page closed while the picker was open', (
      tester,
    ) async {
      final original = File('${root.path}/original.png');
      final pickerReturns = Completer<void>();
      await tester.runAsync(() async {
        original.writeAsBytesSync(await _png());
      });
      await tester.pumpWidget(
        _app(
          ChatBackgroundPage(
            imagePicker: _FakePicker(
              original.path,
              returnsWhen: pickerReturns.future,
            ),
          ),
        ),
      );

      await tester.tap(_tile('image'));
      await tester.pumpWidget(_app(const SizedBox()));
      await tester.runAsync(() async {
        pickerReturns.complete();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });

      expect(_store.accountBackground, const PlainChatBackground());
      expect(Directory(accountDir).listSync(), isEmpty);
    });

    group('the scrim slider', () {
      const image = ImageChatBackground('image-a');

      Slider slider(WidgetTester tester) => tester.widget<Slider>(_scrimSlider);

      Future<void> showPage(
        WidgetTester tester, {
        String? roomId,
        Brightness brightness = Brightness.light,
      }) async {
        await tester.pumpWidget(
          _app(ChatBackgroundPage(roomId: roomId), brightness: brightness),
        );
        await tester.pump(const Duration(seconds: 1));
      }

      testWidgets('shows only for a chosen image', (tester) async {
        await tester.runAsync(() => _store.setAccountBackground(_gradient));
        await showPage(tester);
        expect(_scrimSlider, findsNothing);

        await tester.runAsync(() => _store.setAccountBackground(image));
        await tester.pump();
        expect(_scrimSlider, findsOneWidget);
      });

      testWidgets('leaves a room that follows the account to the account', (
        tester,
      ) async {
        await tester.runAsync(() => _store.setAccountBackground(image));
        await showPage(tester, roomId: _room);

        expect(_scrimSlider, findsNothing);
      });

      testWidgets('names and sets what the brightness uses', (tester) async {
        await tester.runAsync(() => _store.setAccountBackground(image));

        await showPage(tester);
        expect(find.text('Image fading'), findsOneWidget);
        expect(slider(tester).value, ImageChatBackground.defaultLightScrim);
        slider(tester).onChanged!(0.1);
        final light = _store.accountBackground as ImageChatBackground;
        expect(light.lightScrim, 0.1);
        expect(light.darkScrim, ImageChatBackground.defaultDarkScrim);

        await showPage(tester, brightness: Brightness.dark);
        expect(find.text('Image dimming'), findsOneWidget);
        expect(slider(tester).value, ImageChatBackground.defaultDarkScrim);
        slider(tester).onChanged!(0.8);
        final dark = _store.accountBackground as ImageChatBackground;
        expect(dark.darkScrim, 0.8);
        expect(dark.lightScrim, 0.1);
      });

      testWidgets('adjusts the room it was opened for', (tester) async {
        await tester.runAsync(() async {
          await _store.setAccountBackground(image);
          await _store.setRoomBackground(_room, image);
        });
        await showPage(tester, roomId: _room);

        slider(tester).onChanged!(0.1);

        expect(
          (_store.roomOverride(_room)! as ImageChatBackground).lightScrim,
          0.1,
        );
        expect(_store.accountBackground, image);
      });

      testWidgets('previews while it moves and saves when it stops', (
        tester,
      ) async {
        await tester.runAsync(() => _store.setAccountBackground(image));
        await showPage(tester);
        final settings = File('$accountDir/settings.json');
        final before = settings.readAsStringSync();

        final gesture = await tester.startGesture(
          tester.getCenter(_scrimSlider),
        );
        await gesture.moveBy(const Offset(60, 0));
        await tester.pump();

        final moved = _store.accountBackground as ImageChatBackground;
        expect(moved.lightScrim, greaterThan(image.lightScrim));
        expect(
          find.descendant(
            of: _tile('image'),
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is ColoredBox &&
                  widget.color.a == moved.lightScrim &&
                  widget.color.toARGB32() & 0xFFFFFF ==
                      _theme(Brightness.light).colorScheme.surface.toARGB32() &
                          0xFFFFFF,
            ),
          ),
          findsOneWidget,
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        expect(settings.readAsStringSync(), before);

        await tester.runAsync(() async {
          await gesture.up();
          for (var wait = 0; wait < 200; wait++) {
            if (settings.readAsStringSync() != before) {
              break;
            }
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
        });
        await tester.pump();
        expect(settings.readAsStringSync(), isNot(before));

        await tester.runAsync(() async {
          _store.clear();
          await load(accountDir);
        });
        expect(_store.accountBackground, moved);
      });
    });

    testWidgets('waits for the account to load before taking a choice', (
      tester,
    ) async {
      final directory = Completer<String>();
      late final Future<void> loading;
      await tester.runAsync(() async {
        _store.clear();
        loading = _store.reload(directory: () => directory.future);
      });
      await tester.pumpWidget(_app(const ChatBackgroundPage()));

      bool isTappable() =>
          tester
              .widget<InkWell>(
                find.descendant(
                  of: _tile(ChatBackgroundPreset.secondary.id),
                  matching: find.byType(InkWell),
                ),
              )
              .onTap !=
          null;
      expect(isTappable(), isFalse);

      await tester.runAsync(() async {
        directory.complete(accountDir);
        await loading;
      });
      await tester.pump();
      expect(isTappable(), isTrue);

      await tapAndWait(
        tester,
        _tile(ChatBackgroundPreset.secondary.id),
        until: () => File('$accountDir/settings.json').existsSync(),
      );
      expect(_store.accountBackground, _solid);
    });
  });

  group('the store', () {
    test('finds what it saved after the account starts again', () async {
      await _store.setAccountBackground(_gradient);
      await _store.setRoomBackground(_room, _solid);

      _store.clear();
      expect(_store.backgroundOf(_room), const PlainChatBackground());
      await load(accountDir);

      expect(_store.accountBackground, _gradient);
      expect(_store.backgroundOf(_room), _solid);
      expect(_store.backgroundOf(_otherRoom), _gradient);
    });

    test('keeps the backgrounds of accounts apart', () async {
      await _store.setAccountBackground(_gradient);
      await _store.setRoomBackground(_room, _solid);

      AccountSession.end();
      _store.clear();
      await load('${root.path}/next-account');

      expect(_store.backgroundOf(_room), const PlainChatBackground());
      await _store.setAccountBackground(_solid);

      AccountSession.end();
      _store.clear();
      await load(accountDir);
      expect(_store.accountBackground, _gradient);
    });

    test('drops a load that the end of its account overtook', () async {
      await _store.setAccountBackground(_gradient);
      _store.clear();

      final loading = load(accountDir);
      AccountSession.end();
      await loading;

      expect(_store.accountBackground, const PlainChatBackground());
    });

    test('drops an image whose account ended while it was copied', () async {
      final original = File('${root.path}/original.png')
        ..writeAsBytesSync(await _png());

      final adopting = _store.adoptImage(
        XFile(original.path),
        session: AccountSession.current,
        isWanted: () => true,
      );
      AccountSession.end();
      await adopting;

      expect(_store.accountBackground, const PlainChatBackground());
      expect(Directory(accountDir).listSync(), isEmpty);
    });

    test('keeps a change from a load of the same account in flight', () async {
      await _store.setAccountBackground(_gradient);
      final directory = Completer<String>();
      final loading = _store.reload(directory: () => directory.future);

      await _store.setAccountBackground(_solid);
      File('$accountDir/settings.json')
          .writeAsStringSync(jsonEncode({'account': _gradient.toJson()}));
      directory.complete(accountDir);
      await loading;

      expect(_store.accountBackground, _solid);
    });

    test('changes nothing until the account has loaded', () async {
      _store.clear();

      await _store.setAccountBackground(_solid);
      await _store.setRoomBackground(_room, _solid);

      expect(_store.accountBackground, const PlainChatBackground());
      expect(_store.roomOverride(_room), isNull);
    });

    test('finds the last write of an account it comes back to', () async {
      final release = Completer<void>();
      _store.beforeWrite = () => release.future;
      final saving = _store.setAccountBackground(_solid);

      AccountSession.end();
      _store.clear();
      final loading = load(accountDir);
      release.complete();
      await Future.wait([saving, loading]);

      expect(_store.accountBackground, _solid);
    });

    test('never brings back the directory of a removed account', () async {
      final release = Completer<void>();
      _store.beforeWrite = () => release.future;
      final saving = _store.setAccountBackground(_solid);

      AccountSession.end();
      _store.clear();
      Directory(accountDir).deleteSync(recursive: true);
      release.complete();
      await saving;

      expect(Directory(accountDir).existsSync(), isFalse);
    });

    test(
      'keeps a replaced image while the change could not be saved',
      () async {
        const image = ImageChatBackground('image-a');
        final file = File('$accountDir/${image.file}')..writeAsStringSync('');
        await _store.setAccountBackground(image);
        final settings = File('$accountDir/settings.json')..deleteSync();
        Directory(settings.path).createSync();
        File('${settings.path}/in-the-way').writeAsStringSync('');

        await _store.setAccountBackground(_solid);

        expect(file.existsSync(), isTrue);
      },
    );

    test('falls back to the defaults for a scrim it cannot use', () async {
      final image = {'kind': 'image', 'file': 'image-a'};
      File('$accountDir/settings.json').writeAsStringSync(
        jsonEncode({
          'account': image,
          'rooms': {
            _room: {...image, 'darkScrim': 'much', 'lightScrim': null},
            _otherRoom: {...image, 'darkScrim': 7, 'lightScrim': -1},
          },
        }),
      );

      _store.clear();
      await load(accountDir);

      const defaults = ImageChatBackground('image-a');
      expect(_store.accountBackground, defaults);
      expect(defaults.darkScrim, 0.6);
      expect(defaults.lightScrim, 0.5);
      expect(_store.roomOverride(_room), defaults);
      expect(
        _store.roomOverride(_otherRoom),
        const ImageChatBackground(
          'image-a',
          darkScrim: ImageChatBackground.maxScrim,
          lightScrim: 0,
        ),
      );
    });

    test('keeps an image a scrim tells apart from its other use', () async {
      const image = ImageChatBackground('image-a');
      final file = File('$accountDir/${image.file}')..writeAsStringSync('');
      await _store.setAccountBackground(image);
      await _store.setRoomBackground(_room, image);
      _store.previewImageScrim(0.1, brightness: Brightness.light);
      await _store.saveImageScrim();

      await _store.clearRoomBackground(_room);

      expect(file.existsSync(), isTrue);
    });

    test('ignores a scrim for a background without an image', () async {
      await _store.setAccountBackground(_solid);

      _store.previewImageScrim(0.1, brightness: Brightness.light);

      expect(_store.accountBackground, _solid);
    });

    test('ignores a damaged settings file', () async {
      await _store.setAccountBackground(_gradient);
      File('$accountDir/settings.json').writeAsStringSync('{');

      _store.clear();
      await load(accountDir);

      expect(_store.accountBackground, const PlainChatBackground());
    });

    test('deletes an image nothing shows any more', () async {
      const image = ImageChatBackground('image-a');
      final file = File('$accountDir/${image.file}')..writeAsStringSync('');
      await _store.setAccountBackground(image);
      await _store.setRoomBackground(_room, image);

      await _store.clearRoomBackground(_room);
      expect(file.existsSync(), isTrue, reason: 'the account still shows it');

      await _store.setAccountBackground(_solid);
      expect(file.existsSync(), isFalse);
    });
  });

  group('the timeline layer', () {
    Future<void> pumpLayer(
      WidgetTester tester, {
      required Brightness brightness,
    }) async {
      await tester.pumpWidget(
        _app(
          const ChatBackgroundLayer(
            roomId: _room,
            child: Center(
              child: ChatBackgroundLabelBackdrop(child: Text('Joined')),
            ),
          ),
          brightness: brightness,
        ),
      );
      // MaterialApp animates between themes.
      await tester.pump(const Duration(seconds: 1));
    }

    Finder scrimOf(Color color) => find.byWidgetPredicate(
      (widget) => widget is ColoredBox && widget.color == color,
    );

    Finder labelBackdrop() => find.descendant(
      of: find.byType(ChatBackgroundLabelBackdrop),
      matching: find.byType(CustomPaint),
    );

    testWidgets('takes an image towards the brightness of the UI', (
      tester,
    ) async {
      const image = ImageChatBackground('image-a');
      await tester.runAsync(() => _store.setRoomBackground(_room, image));
      final dark = _theme(Brightness.dark);
      final light = _theme(Brightness.light).colorScheme;

      await pumpLayer(tester, brightness: Brightness.dark);
      expect(
        scrimOf(dark.extension<ScrimColors>()!.strong),
        findsOneWidget,
        reason: 'unadjusted, dark mode keeps the strong scrim',
      );

      await pumpLayer(tester, brightness: Brightness.light);
      expect(
        scrimOf(light.surface.withValues(alpha: image.lightScrim)),
        findsOneWidget,
      );
    });

    testWidgets('covers an image as far as it was adjusted', (tester) async {
      const image = ImageChatBackground(
        'image-a',
        darkScrim: 0.25,
        lightScrim: 0.75,
      );
      await tester.runAsync(() => _store.setRoomBackground(_room, image));

      await pumpLayer(tester, brightness: Brightness.dark);
      expect(
        scrimOf(
          _theme(Brightness.dark).colorScheme.scrim.withValues(alpha: 0.25),
        ),
        findsOneWidget,
      );

      await pumpLayer(tester, brightness: Brightness.light);
      expect(
        scrimOf(
          _theme(Brightness.light).colorScheme.surface.withValues(alpha: 0.75),
        ),
        findsOneWidget,
      );
    });

    testWidgets('leaves an image bare at no scrim at all', (tester) async {
      const image = ImageChatBackground('image-a', darkScrim: 0, lightScrim: 0);
      await tester.runAsync(() => _store.setRoomBackground(_room, image));

      await pumpLayer(tester, brightness: Brightness.dark);

      expect(
        find.descendant(
          of: find.byType(ChatBackgroundFill),
          matching: find.byType(ColoredBox),
        ),
        findsNothing,
      );
    });

    testWidgets('leaves a preset undimmed', (tester) async {
      await tester.runAsync(() => _store.setRoomBackground(_room, _solid));
      final strong = ScrimColors.from(_theme(Brightness.dark).colorScheme);

      await pumpLayer(tester, brightness: Brightness.dark);

      expect(scrimOf(strong.strong), findsNothing);
    });

    testWidgets('decodes an image for the window, not at its full size', (
      tester,
    ) async {
      const image = ImageChatBackground('image-a');
      await tester.runAsync(() => _store.setRoomBackground(_room, image));
      tester.view.physicalSize = const Size(1000, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await pumpLayer(tester, brightness: Brightness.light);

      final provider =
          tester.widget<Image>(find.byType(Image)).image
              as DisplaySizedStillFile;
      expect((provider.width, provider.height), (1024, 768));
    });

    testWidgets('backs bare labels only while a background shows', (
      tester,
    ) async {
      await pumpLayer(tester, brightness: Brightness.light);
      final plainSize = tester.getSize(find.text('Joined'));
      expect(labelBackdrop(), findsNothing);

      await tester.runAsync(() => _store.setRoomBackground(_room, _gradient));
      await tester.pump();

      expect(labelBackdrop(), findsOneWidget);
      expect(tester.getSize(find.text('Joined')), plainSize);
    });

    testWidgets('follows the account when the room sets nothing', (
      tester,
    ) async {
      await pumpLayer(tester, brightness: Brightness.light);

      await tester.runAsync(() => _store.setAccountBackground(_gradient));
      await tester.pump();
      expect(find.byType(DecoratedBox), findsOneWidget);

      await tester.runAsync(
        () => _store.setRoomBackground(_room, const PlainChatBackground()),
      );
      await tester.pump();
      expect(find.byType(DecoratedBox), findsNothing);
    });
  });

  test('presets follow the theme and keep text readable on them', () {
    for (final accent in AppAccentColor.values) {
      final light = ColorScheme.fromSeed(seedColor: accent.seedColor);
      final dark = ColorScheme.fromSeed(
        seedColor: accent.seedColor,
        brightness: Brightness.dark,
      );
      for (final preset in ChatBackgroundPreset.values) {
        final lightDecoration =
            chatBackgroundDecoration(preset, light) as BoxDecoration;
        final darkDecoration =
            chatBackgroundDecoration(preset, dark) as BoxDecoration;
        expect(lightDecoration, isNot(darkDecoration));
        for (final (scheme, decoration) in [
          (light, lightDecoration),
          (dark, darkDecoration),
        ]) {
          final colors = switch (decoration.gradient) {
            final Gradient gradient => gradient.colors,
            _ => [decoration.color!],
          };
          for (final color in colors) {
            expect(
              _contrast(scheme.onSurface, color),
              greaterThanOrEqualTo(4.5),
              reason: '${accent.id} ${preset.id} ${scheme.brightness}',
            );
          }
        }
      }
    }
  });
}
