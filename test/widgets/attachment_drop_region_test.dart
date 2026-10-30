import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/attachments/attachment_transfer.dart';
import 'package:meteor/services/attachments/file_transfer.dart';
import 'package:meteor/widgets/attachment_drop_region.dart';

void main() {
  late StreamController<AttachmentDragEvent> drags;
  late List<TransferredFiles> dropped;
  const files = TransferredFiles(uriList: 'file:///tmp/a.png');

  setUp(() {
    drags = StreamController<AttachmentDragEvent>.broadcast();
    dropped = [];
  });

  tearDown(() => drags.close());

  Future<void> pumpRegion(WidgetTester tester, {bool enabled = true}) {
    return tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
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
    await tester.pump();
    expect(find.text('Drop files to send them'), findsNothing);
    expect(dropped, [files]);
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
}
