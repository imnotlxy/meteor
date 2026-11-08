import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The leftover toasts of calls are found by the `launch` argument the
/// Windows runner reads from the Action Center, under the names Dart reads.
void main() {
  final runner = File('windows/runner/toast_history.cpp').readAsStringSync();
  final dart = File('lib/services/notification_service.dart')
      .readAsStringSync();

  test('the runner answers the channel and method Dart calls', () {
    const channel = 'cc.lxy.meteor/toast_history';
    expect(runner, contains('"$channel"'));
    expect(dart, contains("MethodChannel('$channel')"));
    expect(runner, contains('call.method_name() == "delivered"'));
    expect(dart, contains("invokeListMethod<Object?>('delivered')"));
  });

  test(
    "each toast tells its tag and the launch argument it was shown with",
    () {
      expect(runner, contains('EncodableValue("tag")'));
      expect(runner, contains('EncodableValue("launch")'));
      expect(runner, contains('GetAttribute(L"launch")'));
      expect(
        dart,
        contains("{'tag': final String tag, 'launch': final String? launch}"),
      );
    },
  );

  test('the runner is built with the history and links WinRT', () {
    final cmake = File('windows/runner/CMakeLists.txt').readAsStringSync();
    expect(cmake, contains('"toast_history.cpp"'));
    expect(cmake, contains('"windowsapp.lib"'));
    final window = File('windows/runner/flutter_window.cpp').readAsStringSync();
    expect(window, contains('toast_history_.Attach('));
  });
}
