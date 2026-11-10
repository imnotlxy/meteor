/// What another app shared with Meteor, as the platform runner hands it over.
library;

/// A file another app shared, copied by the runner to [path], where it stays
/// until the share is finished.
class SharedFile {
  final String path;
  final String name;
  final String? mimeType;
  final int size;

  const SharedFile({
    required this.path,
    required this.name,
    this.mimeType,
    required this.size,
  });

  factory SharedFile.fromMap(Map<Object?, Object?> map) => SharedFile(
    path: map['path']! as String,
    name: map['name']! as String,
    mimeType: map['mimeType'] as String?,
    size: (map['size']! as num).toInt(),
  );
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
