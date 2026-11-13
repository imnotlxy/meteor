import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/widgets/attachment_drop_region.dart';
import 'package:meteor_files/meteor_files.dart';

import '../support/animation_controller_watch.dart';

void main() {
  late StreamController<AttachmentDragEvent> drags;
  late List<TransferredFiles> dropped;
  const files = TransferredFiles(uriList: 'file:///tmp/a.png');

  setUp(() {
    drags = StreamController<AttachmentDragEvent>.broadcast();
    dropped = [];
  });

  tearDown(() => drags.close());

  Future<void> pumpRegion(
    WidgetTester tester, {
    bool enabled = true,
    bool reducedMotion = false,
  }) {
    return tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(disableAnimations: reducedMotion),
          child: child!,
        ),
        home: Row(
          children: [
            const SizedBox(width: 200),
            Expanded(
              child: AttachmentDropRegion(
                enabled: enabled,
                drags: drags.stream,
                onDrop: dropped.add,
                child: const SizedBox.expand(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  testWidgets('highlights while a drag hovers it and takes the drop', (
    tester,
  ) async {
    await pumpRegion(tester);

    drags.add(const AttachmentDragOver(Offset(400, 300)));
    await tester.pump();
    expect(find.text('Drop files to send them'), findsOne);

    drags
      ..add(const AttachmentDragLeave())
      ..add(AttachmentDrop(const Offset(400, 300), files));
    await tester.pump();
    expect(dropped, [files]);
    await tester.pump(Durations.short2);
    await tester.pump();
    expect(find.text('Drop files to send them'), findsNothing);
  });

  testWidgets('ignores drags and drops outside it', (tester) async {
    await pumpRegion(tester);

    drags.add(const AttachmentDragOver(Offset(100, 300)));
    await tester.pump();
    expect(find.text('Drop files to send them'), findsNothing);

    drags.add(AttachmentDrop(const Offset(100, 300), files));
    await tester.pump();
    expect(dropped, isEmpty);
  });

  testWidgets('a disabled region takes nothing', (tester) async {
    await pumpRegion(tester, enabled: false);

    drags
      ..add(const AttachmentDragOver(Offset(400, 300)))
      ..add(AttachmentDrop(const Offset(400, 300), files));
    await tester.pump();
    expect(find.text('Drop files to send them'), findsNothing);
    expect(dropped, isEmpty);
  });

  testWidgets(
    'a region hidden offstage leaves the drop to the pane shown over it',
    (tester) async {
      final hiddenDrops = <TransferredFiles>[];
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: Stack(
            children: [
              Offstage(
                child: AttachmentDropRegion(
                  enabled: true,
                  drags: drags.stream,
                  onDrop: hiddenDrops.add,
                  child: const SizedBox.expand(),
                ),
              ),
              AttachmentDropRegion(
                enabled: true,
                drags: drags.stream,
                onDrop: dropped.add,
                child: const SizedBox.expand(),
              ),
            ],
          ),
        ),
      );

      drags.add(const AttachmentDragOver(Offset(400, 300)));
      await tester.pump();
      expect(
        find.text('Drop files to send them', skipOffstage: false),
        findsOne,
      );

      drags.add(AttachmentDrop(const Offset(400, 300), files));
      await tester.pump();
      expect(hiddenDrops, isEmpty);
      expect(dropped, [files]);
    },
  );

  testWidgets('overlapping regions take one drop only once', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: Stack(
          children: [
            for (var i = 0; i < 2; i++)
              AttachmentDropRegion(
                enabled: true,
                drags: drags.stream,
                onDrop: dropped.add,
                child: const SizedBox.expand(),
              ),
          ],
        ),
      ),
    );

    drags.add(AttachmentDrop(const Offset(400, 300), files));
    await tester.pump();
    expect(dropped, [files]);
  });

  group('the highlight', () {
    const hint = 'Drop files to send them';

    /// Hands the region [event] and builds what it makes of it, without
    /// letting time pass.
    Future<void> drag(WidgetTester tester, AttachmentDragEvent event) async {
      drags.add(event);
      await tester.pump();
      await tester.pump();
    }

    Finder fade() => find.descendant(
      of: find.byType(AttachmentDropRegion),
      matching: find.byType(FadeTransition),
    );

    double opacity(WidgetTester tester) =>
        tester.widget<FadeTransition>(fade()).opacity.value;

    bool rests(WidgetTester tester) => identical(
      tester.widget<FadeTransition>(fade()).opacity,
      kAlwaysCompleteAnimation,
    );

    Size highlightSize(WidgetTester tester) => tester.getSize(
      find
          .ancestor(of: find.text(hint), matching: find.byType(Container))
          .first,
    );

    testWidgets('fades in over the shortest step, at its full size', (
      tester,
    ) async {
      await pumpRegion(tester);
      await drag(tester, const AttachmentDragOver(Offset(400, 300)));
      final fullSize = highlightSize(tester);
      expect(opacity(tester), 0);

      await tester.pump(Durations.short2 ~/ 6);
      expect(
        opacity(tester),
        inExclusiveRange(0, 0.5),
        reason: 'a frame into it, most of the fade is still to be seen',
      );
      await tester.pump(Durations.short2 ~/ 3);
      expect(opacity(tester), inExclusiveRange(0, 1));
      expect(highlightSize(tester), fullSize);
      expect(
        tester
            .widgetList<Transform>(
              find.ancestor(
                of: find.text(hint),
                matching: find.byType(Transform),
              ),
            )
            .map((transform) => transform.transform.isIdentity()),
        everyElement(isTrue),
        reason: 'it neither grows nor moves',
      );

      await tester.pump(
        Durations.short2 - Durations.short2 ~/ 6 - Durations.short2 ~/ 3,
      );
      expect(opacity(tester), 1);
      await tester.pump(const Duration(milliseconds: 1));
      expect(rests(tester), isTrue);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('fades out once the drag leaves, and leaves nothing behind', (
      tester,
    ) async {
      await pumpRegion(tester);
      await drag(tester, const AttachmentDragOver(Offset(400, 300)));
      await tester.pumpAndSettle();
      final controllers = AnimationControllerWatch();
      addTearDown(controllers.dispose);

      await drag(tester, const AttachmentDragLeave());
      await tester.pump(Durations.short2 ~/ 2);
      expect(opacity(tester), inExclusiveRange(0, 1));

      await tester.pump(Durations.short2 ~/ 2);
      await tester.pump(const Duration(milliseconds: 1));
      expect(find.text(hint), findsNothing);
      expect(controllers.created, isNotEmpty);
      expect(controllers.undisposed, isEmpty);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('a drag that slips out over the edge and back does not blink', (
      tester,
    ) async {
      await pumpRegion(tester);
      await drag(tester, const AttachmentDragOver(Offset(400, 300)));
      await tester.pumpAndSettle();

      await drag(tester, const AttachmentDragOver(Offset(100, 300)));
      await tester.pump(Durations.short2 ~/ 4);
      final dipped = opacity(tester);
      expect(dipped, inExclusiveRange(0, 1));

      await drag(tester, const AttachmentDragOver(Offset(400, 300)));
      final turned = opacity(tester);
      expect(turned, greaterThanOrEqualTo(dipped - 0.05));
      var lowest = turned;
      for (var frame = 0; frame < 10; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
        final now = opacity(tester);
        if (now < lowest) {
          lowest = now;
        }
      }
      expect(
        lowest,
        greaterThanOrEqualTo(dipped - 0.05),
        reason: 'it turns around where it is and never fades further',
      );
      expect(dipped, greaterThan(0.3), reason: 'it never went near nothing');
      expect(opacity(tester), 1);
    });

    testWidgets('goes away when the region is disabled', (tester) async {
      await pumpRegion(tester);
      await drag(tester, const AttachmentDragOver(Offset(400, 300)));
      await tester.pumpAndSettle();

      await pumpRegion(tester, enabled: false);
      await tester.pumpAndSettle();
      expect(find.text(hint), findsNothing);
    });

    testWidgets('comes and goes at once under reduced motion', (tester) async {
      await pumpRegion(tester, reducedMotion: true);

      await drag(tester, const AttachmentDragOver(Offset(400, 300)));
      expect(opacity(tester), 1);
      expect(rests(tester), isTrue);

      await drag(tester, const AttachmentDragLeave());
      expect(find.text(hint), findsNothing);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });
  });
}
