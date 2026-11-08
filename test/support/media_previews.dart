import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/media_preview_config.dart';
import 'package:meteor/services/media_preview_policy.dart';

/// Media stays hidden until the account's settings are known; tests about
/// how media shows start from Element's defaults, as an account without
/// settings does.
void showMediaPreviews() {
  setUp(() {
    MediaPreviewPolicy.instance.config.value = const MediaPreviewConfig();
  });
  tearDown(MediaPreviewPolicy.instance.clear);
}
