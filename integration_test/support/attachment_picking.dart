import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';

import 'meteor_app.dart';

/// Answers the file dialog, which a headless session cannot show, and the
/// photo picker that phones pick media with instead.
class PickedFiles extends FileSelectorPlatform {
  PickedFiles(this.path, {this.mimeType = 'image/jpeg'});

  final String path;
  final String mimeType;

  void install() {
    FileSelectorPlatform.instance = this;
    ImagePickerPlatform.instance = _PickedMedia(this);
  }

  @override
  Future<List<XFile>> openFiles({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async => [XFile(path, mimeType: mimeType)];
}

class _PickedMedia extends ImagePickerPlatform {
  _PickedMedia(this._files);

  final PickedFiles _files;

  @override
  Future<List<XFile>> getMedia({required MediaOptions options}) async => [
    XFile(_files.path, mimeType: _files.mimeType),
  ];
}

/// Answers the image picker, whose Linux implementation opens a dialog of its
/// own rather than going through [FileSelectorPlatform].
class PickedImage extends ImagePickerPlatform {
  PickedImage(this.path);

  final String path;

  @override
  Future<XFile?> getImageFromSource({
    required ImageSource source,
    ImagePickerOptions options = const ImagePickerOptions(),
  }) async => XFile(path);
}

/// Opens the attachment preview on what [PickedFiles] answers with.
Future<void> pickAttachment(MeteorApp app) async {
  await app.tap(find.byTooltip('Attach'));
  await app.tap(find.text('Media'));
  await app.waitFor(find.text('Send original'));
}

Future<void> sendAndWaitForClose(MeteorApp app) async {
  await app.tap(find.text('Send'));
  await app.waitUntil(
    'the preview to close',
    () => !find.text('Send original').tryEvaluate(),
  );
}
