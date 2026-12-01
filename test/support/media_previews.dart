import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/media_preview_config.dart';
import 'package:meteor/services/account_scope.dart';

/// Media stays hidden until the account's settings are known; tests about
/// how media shows start from Element's defaults, as an account without
/// settings does.
void showMediaPreviews() {
  setUp(() {
    AccountScope.forTesting.mediaPreviews.config.value =
        const MediaPreviewConfig();
  });
  tearDown(AccountScope.endForTesting);
}
