import 'package:meteor/models/json.dart';

/// MSC4278: where others' images and videos show before the user asks for
/// them. Mirrors `MediaPreviewsData` in `native/meteor-dto/src/account.rs`.
enum MediaPreviewMode {
  on,

  /// Only in rooms whose join rule keeps strangers out, direct chats too.
  private,
  off,
}

/// The account's media preview settings, synced as account data so that
/// they follow it across devices and Element clients. Mirrors
/// `MediaPreviewConfigData`.
class MediaPreviewConfig {
  final MediaPreviewMode mediaPreviews;
  final bool hidesInviteAvatars;

  const MediaPreviewConfig({
    this.mediaPreviews = MediaPreviewMode.on,
    this.hidesInviteAvatars = false,
  });

  factory MediaPreviewConfig.fromJson(JsonMap json) => MediaPreviewConfig(
    mediaPreviews: enumFromJson(
      MediaPreviewMode.values,
      json.string('mediaPreviews'),
    ),
    hidesInviteAvatars: json.boolean('hidesInviteAvatars'),
  );

  @override
  bool operator ==(Object other) =>
      other is MediaPreviewConfig &&
      other.mediaPreviews == mediaPreviews &&
      other.hidesInviteAvatars == hidesInviteAvatars;

  @override
  int get hashCode => Object.hash(mediaPreviews, hidesInviteAvatars);
}
