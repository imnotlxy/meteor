import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';

Future<Motion> _motion(WidgetTester tester, {required bool reduced}) async {
  late Motion motion;
  await tester.pumpWidget(
    MediaQuery(
      data: MediaQueryData(disableAnimations: reduced),
      child: Builder(
        builder: (context) {
          motion = Motion.of(context);
          return const SizedBox.shrink();
        },
      ),
    ),
  );
  return motion;
}

List<Duration> _steps(Motion motion) => [
  motion.short2,
  motion.short3,
  motion.short4,
  motion.medium1,
  motion.medium2,
  motion.medium4,
];

void main() {
  testWidgets('the steps are those of Material 3', (tester) async {
    final motion = await _motion(tester, reduced: false);

    expect(motion.isReduced, isFalse);
    expect(_steps(motion), const [
      Duration(milliseconds: 100),
      Duration(milliseconds: 150),
      Duration(milliseconds: 200),
      Duration(milliseconds: 250),
      Duration(milliseconds: 300),
      Duration(milliseconds: 400),
    ]);
    expect(Motion.enter, Easing.emphasizedDecelerate);
    expect(Motion.exit, Easing.emphasizedAccelerate);
    expect(Motion.inPlace, Easing.standard);
  });

  testWidgets('every step takes no time under reduced motion', (tester) async {
    final motion = await _motion(tester, reduced: true);

    expect(motion.isReduced, isTrue);
    expect(_steps(motion), everyElement(Duration.zero));
  });

  // These run for as long as they show and hold still under reduced motion
  // on their own.
  const loopingAnimations = {
    'lib/pages/call/call_widgets.dart',
    'lib/widgets/animated_ellipsis.dart',
  };

  test('animations take their duration from the motion scale', () {
    final hardcodedDuration = RegExp(
      r'\b(duration|transitionDuration|reverseDuration): '
      r'(const )?Duration\(milliseconds:',
    );
    final offenders = [
      for (final file in Directory('lib').listSync(recursive: true))
        if (file is File &&
            file.path.endsWith('.dart') &&
            !loopingAnimations.contains(file.path) &&
            hardcodedDuration.hasMatch(file.readAsStringSync()))
          file.path,
    ];
    expect(offenders, isEmpty);
  });
}
