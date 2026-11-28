import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';

const _fileSelectorChannel = MethodChannel('plugins.flutter.io/file_selector');

void main() {
  late Directory folder;
  late FakeNative native;

  setUp(() {
    folder = Directory.systemTemp.createTempSync('edited-image-save');
    native = FakeNative();
    MeteorNative.instanceForTesting = native;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          _fileSelectorChannel,
          (call) async => '${folder.path}/edited',
        );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_fileSelectorChannel, null);
    MeteorNative.instanceForTesting = null;
    folder.deleteSync(recursive: true);
  });

  testWidgets('an edited image is saved by Rust, which replaces the chosen '
      'file only once it has all of it', (tester) async {
    final bytes = Uint8List.fromList([137, 80, 78, 71, 1, 2, 3]);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: const Scaffold(body: Text('gallery')),
      ),
    );
    final context = tester.element(find.text('gallery'));

    await tester.runAsync(() => saveEditedGalleryImage(context, bytes));
    await tester.pump();

    final saves = [
      for (final command in native.commands)
        if (command.name == 'save_file') command,
    ];
    expect(saves, hasLength(1));
    expect(saves.single.args, {'destinationPath': '${folder.path}/edited.png'});
    expect(saves.single.payload, bytes);
    expect(folder.listSync(), isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
}
