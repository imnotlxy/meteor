import 'package:meteor/services/push/push_background.dart';
import 'package:meteor_unifiedpush/meteor_unifiedpush.dart';

/// What Android's UnifiedPush plugin runs, in an engine of its own, for
/// pushes that come while the app is not in front.
@pragma('vm:entry-point')
Future<void> unifiedPushBackgroundMain() =>
    UnifiedPushBackground.listen(handleUnifiedPush);
