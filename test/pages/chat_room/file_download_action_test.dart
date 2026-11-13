import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/media/file_download.dart';
import 'package:meteor/services/file_downloads.dart';
import 'package:meteor/services/transfers.dart';

void main() {
  late Completer<String?> pickedLocation;
  late FileDownload download;

  setUp(() {
    pickedLocation = Completer<String?>();
    download =
        FileDownloads(
          store: TransferStore.forTesting(),
          exportsDownloads: false,
          temporaryDirectory: () async => Directory.systemTemp,
          pickLocation: ({required fileName, required confirmButtonText}) =>
              pickedLocation.future,
          startDownload: ({
            required roomId,
            required fileSource,
            required destinationPath,
            required fileName,
            declaredSize,
          }) async => 'download:1',
          export: ({
            required sourcePath,
            required fileName,
            required mimeType,
          }) async => true,
        ).of(
          roomId: '!room:localhost',
          source: 'mxc://localhost/file',
          fileName: 'notes.pdf',
          mimeType: 'application/pdf',
        );
  });

  Future<void> pumpAction(WidgetTester tester, {bool reducedMotion = false}) =>
      tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(disableAnimations: reducedMotion),
              child: Scaffold(
                body: Center(
                  child: ListenableBuilder(
                    listenable: download,
                    builder: (context, _) => FileDownloadAction(
                      download: download,
                      color: Colors.black,
                      onStart: () =>
                          unawaited(download.start(confirmButtonText: 'Save')),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

  Finder startIcon() => find.byIcon(Icons.download_outlined);
  Finder spinner() => find.byType(CircularProgressIndicator);

  double opacityOf(WidgetTester tester, Finder finder) => tester
      .widget<FadeTransition>(
        find.ancestor(of: finder, matching: find.byType(FadeTransition)).first,
      )
      .opacity
      .value;

  double scaleOf(WidgetTester tester, Finder finder) => tester
      .widget<ScaleTransition>(
        find.ancestor(of: finder, matching: find.byType(ScaleTransition)).first,
      )
      .scale
      .value;

  testWidgets('a download that starts swaps its button for a spinner over a '
      'short step', (tester) async {
    await pumpAction(tester);
    expect(opacityOf(tester, startIcon()), 1);

    await tester.tap(startIcon());
    await tester.pump();
    expect(download.isBusy, isTrue);
    expect(startIcon(), findsOneWidget);
    expect(spinner(), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 100));
    final incoming = opacityOf(tester, spinner());
    expect(incoming, inExclusiveRange(0, 1));
    expect(scaleOf(tester, spinner()), incoming);
    expect(opacityOf(tester, startIcon()), inExclusiveRange(0, 1));

    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 1));
    expect(startIcon(), findsNothing);
    expect(opacityOf(tester, spinner()), 1);

    // Starting goes through real file I/O before it asks for a location.
    await tester.runAsync(() async {
      pickedLocation.complete(null);
      while (download.isBusy) {
        await Future<void>.delayed(Duration.zero);
      }
    });
    await tester.pump();
    expect(download.stage, FileDownloadStage.notSaved);
    expect(startIcon(), findsOneWidget);
    expect(spinner(), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 201));
    await tester.pump();
    expect(spinner(), findsNothing);
    expect(opacityOf(tester, startIcon()), 1);
  });

  testWidgets('under reduced motion the spinner takes the place of the button '
      'at once', (tester) async {
    await pumpAction(tester, reducedMotion: true);

    await tester.tap(startIcon());
    await tester.pump();

    expect(startIcon(), findsNothing);
    expect(opacityOf(tester, spinner()), 1);
    await tester.runAsync(() async {
      pickedLocation.complete(null);
      while (download.isBusy) {
        await Future<void>.delayed(Duration.zero);
      }
    });
  });
}
