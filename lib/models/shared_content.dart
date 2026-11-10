/// What another app shared with Meteor, as the platform runner hands it over.
library;

/// A small picture the runner made of a shared picture or video.
class SharedVideoThumbnail {
  final String path;
  final String mimeType;
  final int width;
  final int height;

  const SharedVideoThumbnail({
    required this.path,
    required this.mimeType,
    required this.width,
    required this.height,
  });

  factory SharedVideoThumbnail.fromMap(Map<Object?, Object?> map) =>
      SharedVideoThumbnail(
        path: map['path']! as String,
        mimeType: map['mimeType']! as String,
        width: (map['width']! as num).toInt(),
        height: (map['height']! as num).toInt(),
      );
}

/// A file another app shared, copied by the runner to [path], where it stays
/// until the share is finished.
class SharedFile {
  final String path;
  final String name;
  final String? mimeType;
  final int size;

  /// What the runner read of a picture or a video, where it sends the share
  /// itself and nothing else gets to look at the file.
  final int? width;
  final int? height;
  final int? durationMillis;
  final bool isAnimated;

  /// The small copy of a picture that goes with its message, or the still of
  /// a video.
  final SharedVideoThumbnail? thumbnail;

  /// A small copy of a picture, made for showing what is shared.
  final String? previewPath;

  const SharedFile({
    required this.path,
    required this.name,
    this.mimeType,
    required this.size,
    this.width,
    this.height,
    this.durationMillis,
    this.isAnimated = false,
    this.thumbnail,
    this.previewPath,
  });

  factory SharedFile.fromMap(Map<Object?, Object?> map) {
    final thumbnail = map['thumbnail'] as Map<Object?, Object?>?;
    return SharedFile(
      path: map['path']! as String,
      name: map['name']! as String,
      mimeType: map['mimeType'] as String?,
      size: (map['size']! as num).toInt(),
      width: (map['width'] as num?)?.toInt(),
      height: (map['height'] as num?)?.toInt(),
      durationMillis: (map['durationMillis'] as num?)?.toInt(),
      isAnimated: map['isAnimated'] as bool? ?? false,
      thumbnail: thumbnail == null
          ? null
          : SharedVideoThumbnail.fromMap(thumbnail),
      previewPath: map['previewPath'] as String?,
    );
  }
}

/// One share: text, such as a link, files, or both.
class SharedContent {
  /// Names the share to the runner, which keeps its files until told it is
  /// finished.
  final String id;
  final String? text;
  final List<SharedFile> files;

  /// Files the runner could not read, e.g. as the sender gave no access to
  /// them.
  final int unreadableCount;

  const SharedContent({
    required this.id,
    this.text,
    this.files = const [],
    this.unreadableCount = 0,
  });

  factory SharedContent.fromMap(Map<Object?, Object?> map) => SharedContent(
    id: map['id']! as String,
    text: map['text'] as String?,
    files: [
      for (final file in map['files'] as List<Object?>? ?? const [])
        SharedFile.fromMap(file! as Map<Object?, Object?>),
    ],
    unreadableCount: (map['unreadableCount'] as num?)?.toInt() ?? 0,
  );

  /// Whether nothing of it can be sent.
  bool get isEmpty => (text?.trim().isEmpty ?? true) && files.isEmpty;
}
