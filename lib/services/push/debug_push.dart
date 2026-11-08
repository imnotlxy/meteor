import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/services/push/push_background.dart';

/// Runs a push's data as the FCM background handler does, in the engine the
/// debug build's `DebugPushReceiver` starts, on devices without FCM.
@pragma('vm:entry-point')
Future<void> debugPushMain(List<String> arguments) async {
  if (!kDebugMode || arguments.isEmpty) return;
  WidgetsFlutterBinding.ensureInitialized();
  await handleBackgroundPush(
    jsonDecode(arguments.first) as JsonMap,
    standsInForProvider: true,
  );
}
