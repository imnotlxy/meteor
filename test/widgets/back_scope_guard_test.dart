import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Every [PopScope] of a route hears a refused pop, so a page's own back
/// handling goes through `BackScope`, which leaves back to an open menu.
void main() {
  const backHandlers = {
    'lib/widgets/back_scope.dart',
    'lib/widgets/close_menu_on_back.dart',
  };

  test('pages answer back only through BackScope', () {
    final offenders = [
      for (final file in Directory('lib').listSync(recursive: true))
        if (file is File &&
            file.path.endsWith('.dart') &&
            !backHandlers.contains(file.path) &&
            file.readAsStringSync().contains(RegExp(r'onPopInvoked\w*:')))
          file.path,
    ];
    expect(offenders, isEmpty);
  });
}
