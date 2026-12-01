import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/composer/image_pack_picker.dart';
import 'package:meteor/services/attachments/image_size.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/account_scope.dart';

import '../../support/fake_native.dart';
import '../../support/app_harness.dart';

const _roomId = '!room:localhost';

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA'
  '60e6kgAAAABJRU5ErkJggg==',
);

/// A gallery that stays open until [picked] completes.
class _FakePicker extends ImagePicker {
  final picked = Completer<XFile?>();
  int opened = 0;

  @override
  Future<XFile?> pickImage({
    required ImageSource source,
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
    bool requestFullMetadata = true,
  }) {
    opened++;
    return picked.future;
  }
}

void main() {
  tearDown(() {
    AccountScope.endForTesting();
    MeteorNative.instanceForTesting = null;
  });

  testWidgets('adding again while the gallery is open asks about one image', (
    tester,
  ) async {
    MeteorNative.instanceForTesting = FakeNative(
      responses: {
        'image_packs': [
          {
            'id': 'user',
            'source': 'user',
            'displayName': 'My pack',
            'isEnabledGlobally': false,
            'images': <Object>[],
          },
        ],
      },
    );
    useViewSize(tester, const Size(600, 1200));
    final picker = _FakePicker();
    await pumpApp(
      tester,
      Scaffold(
        body: ImagePackPickerSheet(
          roomId: _roomId,
          imagePicker: picker,
          canSendStickers: true,
        ),
      ),
      locale: const Locale('en'),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Add sticker'));
    await tester.pump();
    await tester.tap(find.text('Add sticker'));
    await tester.pump();
    expect(picker.opened, 1);

    picker.picked.complete(XFile.fromData(_png, name: 'cat.png'));
    // Reading the image's size is done by the engine, outside the fake clock.
    while (find.byType(AlertDialog).evaluate().isEmpty) {
      await tester.runAsync(() => ImageSize.ofBytes(_png));
      await tester.pump();
    }
    expect(find.byType(AlertDialog), findsOneWidget);
  });
}
