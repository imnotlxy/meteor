/// Where photos and videos for a message come from: the system photo picker
/// and camera app on phones, the system file dialog on desktops.
library;

import 'package:file_selector/file_selector.dart' as file_selector;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:image_picker_android/image_picker_android.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';

/// A photo or video the system handed over, checked like any other
/// attachment before it reaches the preview.
typedef PickedMedia = ({String path, String? mimeType});

/// The device has no camera app to take a photo or record a video with.
class NoCameraAppException implements Exception {
  const NoCameraAppException();
}

/// Picks and captures photos and videos. Every method completes empty when
/// the user backs out of the system interface.
abstract interface class MediaPicker {
  /// [filterLabel] names the photos and videos filter of a file dialog.
  Future<List<PickedMedia>> pickMedia({required String filterLabel});

  /// A photo or a video, whichever the user switches the system camera to.
  /// Only for [MediaCamera.photoOrVideo].
  ///
  /// Throws [NoCameraAppException] when there is no camera.
  Future<PickedMedia?> captureMedia();

  /// Throws [NoCameraAppException] when there is no camera app.
  Future<PickedMedia?> takePhoto();

  /// Throws [NoCameraAppException] when there is no camera app.
  Future<PickedMedia?> recordVideo();
}

/// How a platform's system camera is offered.
enum MediaCamera {
  /// Desktops only offer picking.
  none,

  /// One camera the user switches between photo and video in, as iOS's
  /// does: [MediaPicker.captureMedia].
  photoOrVideo,

  /// Android's capture intents each take one kind, so photo and video are
  /// offered apart: [MediaPicker.takePhoto] and [MediaPicker.recordVideo].
  photoAndVideoApart,
}

MediaCamera mediaCameraOf(TargetPlatform platform) => switch (platform) {
  TargetPlatform.iOS => MediaCamera.photoOrVideo,
  TargetPlatform.android => MediaCamera.photoAndVideoApart,
  _ => MediaCamera.none,
};

/// The platform's own interfaces: Android's Photo Picker and iOS's PHPicker
/// for photos and videos together, the camera app through its capture
/// intent on Android and the system camera on iOS, and the file dialog (the
/// portal on Linux) elsewhere.
class SystemMediaPicker implements MediaPicker {
  const SystemMediaPicker();

  // image_picker opens the iOS camera for either a photo or a video, never
  // both, so the camera that offers both is opened by the app itself.
  static const _cameraChannel = MethodChannel('meteor/camera');

  static const _desktopMimeTypes = ['image/*', 'video/*'];
  static const _desktopExtensions = [
    'jpg',
    'jpeg',
    'png',
    'gif',
    'webp',
    'bmp',
    'heic',
    'heif',
    'avif',
    'mp4',
    'm4v',
    'mov',
    'webm',
    'mkv',
    'avi',
    '3gp',
  ];
  static const _desktopUniformTypes = ['public.image', 'public.movie'];

  static ImagePicker _imagePicker() {
    // Without this Android hands the choice to the generic document browser
    // instead of the Photo Picker.
    if (ImagePickerPlatform.instance case final ImagePickerAndroid android) {
      android.useAndroidPhotoPicker = true;
    }
    return ImagePicker();
  }

  static PickedMedia _picked(XFile file) =>
      (path: file.path, mimeType: file.mimeType);

  @override
  Future<List<PickedMedia>> pickMedia({required String filterLabel}) async {
    if (mediaCameraOf(defaultTargetPlatform) != MediaCamera.none) {
      final files = await _imagePicker().pickMultipleMedia();
      return files.map(_picked).toList();
    }
    final files = await file_selector.openFiles(
      acceptedTypeGroups: [
        file_selector.XTypeGroup(
          label: filterLabel,
          mimeTypes: _desktopMimeTypes,
          extensions: _desktopExtensions,
          uniformTypeIdentifiers: _desktopUniformTypes,
        ),
      ],
    );
    return files.map(_picked).toList();
  }

  @override
  Future<PickedMedia?> takePhoto() =>
      _capture(() => _imagePicker().pickImage(source: ImageSource.camera));

  @override
  Future<PickedMedia?> recordVideo() =>
      _capture(() => _imagePicker().pickVideo(source: ImageSource.camera));

  @override
  Future<PickedMedia?> captureMedia() => _capture(() async {
    final captured = await _cameraChannel.invokeMapMethod<String, Object?>(
      'captureMedia',
    );
    if (captured == null) {
      return null;
    }
    return XFile(
      captured['path']! as String,
      mimeType: captured['mimeType'] as String?,
    );
  });

  static Future<PickedMedia?> _capture(Future<XFile?> Function() open) async {
    final XFile? file;
    try {
      file = await open();
    } on PlatformException catch (error) {
      // The code the Android plugin reports when no app takes the intent,
      // which the iOS camera channel reports too when there is no camera.
      if (error.code == 'no_available_camera') {
        throw const NoCameraAppException();
      }
      rethrow;
    }
    return file == null ? null : _picked(file);
  }
}
