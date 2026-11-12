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

  test('loops keep the pace they had', () {
    expect(Motion.ellipsisLoop, const Duration(milliseconds: 1200));
    expect(Motion.ringingLoop, const Duration(milliseconds: 2200));
  });

  testWidgets('every step takes no time under reduced motion', (tester) async {
    final motion = await _motion(tester, reduced: true);

    expect(motion.isReduced, isTrue);
    expect(_steps(motion), everyElement(Duration.zero));
  });

  group('hardcoded animation durations', () {
    test('are found however they are written', () {
      const missedBefore = {
        'across lines': '''
          AnimatedOpacity(
            duration:
                const Duration(
                  milliseconds: 200),
          )''',
        'in seconds': 'AnimatedSize(duration: Duration(seconds: 1))',
        'in a constant': '''
          class _Row {
            static const Duration _fade = Duration(milliseconds: 300);
            Widget build() => AnimatedOpacity(duration: _fade);
          }''',
        'in a qualified constant': '''
          const flash = Duration(milliseconds: 900);
          late final c = AnimationController(duration: _Row.flash);''',
        'set on a controller':
            'controller..duration = const Duration(seconds: 2)',
        'as a route transition':
            'PageRouteBuilder('
            'reverseTransitionDuration: Duration(milliseconds: 90))',
      };
      for (final MapEntry(key: way, value: source) in missedBefore.entries) {
        expect(_animationDurationsIn(source), isNotEmpty, reason: way);
      }
    });

    test('leave other durations and the motion scale alone', () {
      const fine = '''
        static const Duration _debounce = Duration(milliseconds: 250);
        Timer(_debounce, search);
        AnimatedOpacity(duration: Motion.of(context).short4);
        AnimationController(duration: Motion.ringingLoop);
        VideoBadge(duration: item.duration);
        PageRouteBuilder(transitionDuration: Duration.zero);
      ''';
      expect(_animationDurationsIn(fine), isEmpty);
    });

    test('reach AnimatedSize only through MotionAnimatedSize', () {
      final offenders = [
        for (final file in Directory('lib').listSync(recursive: true))
          if (file is File &&
              file.path.endsWith('.dart') &&
              file.path != 'lib/widgets/motion_animated_size.dart' &&
              RegExp(r'\bAnimatedSize\(').hasMatch(file.readAsStringSync()))
            file.path,
      ];
      expect(offenders, isEmpty);
    });

    test('are only in the motion scale', () {
      final offenders = [
        for (final file in Directory('lib').listSync(recursive: true))
          if (file is File &&
              file.path.endsWith('.dart') &&
              file.path != 'lib/theme/motion.dart')
            for (final name in _animationDurationsIn(file.readAsStringSync()))
              if (!_exemptDurations.contains('${file.path}: $name'))
                '${file.path}: $name',
      ];
      expect(offenders, isEmpty);
      for (final exempt in _exemptDurations) {
        final separator = exempt.indexOf(': ');
        final path = exempt.substring(0, separator);
        final name = exempt.substring(separator + 2);
        expect(
          _animationDurationsIn(File(path).readAsStringSync()),
          contains(name),
          reason: '$exempt is no longer there to exempt',
        );
      }
    });
  });
}

/// Durations that look like an animation's but are not, and animations that
/// keep their own pace on purpose.
const _exemptDurations = {
  // The length of the sample voice message the placeholder bar shows.
  'lib/pages/chat_room/composer/compose_bar.dart: '
      'duration: Duration(seconds:',
  // Only runs with animations on; the timeline deletes at once otherwise.
  'lib/pages/chat_room/message_list/message_deletion_dissolve.dart: '
      '_DissolvingRow.duration',
  // The flash shows where a jump landed, and its timing is shared with the
  // flash's own clock.
  'lib/pages/chat_room/message_list/jump_highlight.dart: '
      '_JumpHighlightController.duration',
};

const _durationLiteral =
    r'(?:const\s+)?Duration\(\s*(?:microseconds|milliseconds|seconds|minutes)\s*:';
const _durationTarget =
    r'(?:\b(?:duration|transitionDuration|reverseDuration|'
    r'reverseTransitionDuration)\s*:|\.\.?duration\s*=)\s*';

/// The durations [source] gives animations other than through [Motion]: the
/// literal itself, or the constant holding it, by the name it is used with.
List<String> _animationDurationsIn(String source) {
  final constants = {
    for (final match in RegExp(
      r'\b(?:const|final)\s+(?:Duration\s+)?(\w+)\s*=\s*' + _durationLiteral,
    ).allMatches(source))
      match[1]!,
  };
  return [
    for (final match in RegExp(
      _durationTarget + _durationLiteral,
    ).allMatches(source))
      match[0]!.replaceAll(RegExp(r'\s+'), ' '),
    for (final match in RegExp(
      _durationTarget + r'((?:\w+\.)?(\w+))\b(?!\s*[.(])',
    ).allMatches(source))
      if (constants.contains(match[2])) match[1]!,
  ];
}
