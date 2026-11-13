import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/transfer.dart';
import 'package:meteor/services/file_downloads.dart';
import 'package:meteor/services/transfers.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';
import 'package:meteor/pages/chat_room/media/message_media.dart';

const _roomId = '!room:localhost';
const _source = 'mxc://localhost/report';

Widget _app(Widget child) => MaterialApp(
  locale: const Locale('en'),
  localizationsDelegates: appLocalizationsDelegates,
  supportedLocales: appSupportedLocales,
  home: Scaffold(
    body: Center(child: SizedBox(width: 320, child: child)),
  ),
);

final _fileMessage = ChatMessage(
  id: r'$file',
  senderId: '@me:localhost',
  senderName: 'Me',
  body: '',
  content: const FileContent(
    ChatMediaFile(
      source: _source,
      name: 'report.pdf',
      mimeType: 'application/pdf',
      size: 4 * 1024 * 1024,
    ),
  ),
  timestamp: DateTime(2026),
);

Transfer _download(TransferPhase phase, {int transferred = 0, int? total}) =>
    Transfer(
      id: 'download:1',
      direction: TransferDirection.download,
      roomId: _roomId,
      mediaSource: _source,
      fileName: 'report.pdf',
      phase: phase,
      transferredBytes: transferred,
      totalBytes: total,
      canCancel: phase.isActive,
      canRetry: phase == TransferPhase.failed,
    );

Transfer _upload(TransferPhase phase, {int transferred = 0, int? total}) =>
    Transfer(
      id: 'upload:txn',
      direction: TransferDirection.upload,
      roomId: _roomId,
      transactionId: 'txn',
      fileName: 'holiday.png',
      phase: phase,
      transferredBytes: transferred,
      totalBytes: total,
      canCancel: phase.isActive,
    );

void main() {
  final store = TransferStore.instance;
  late FileDownloads previousDownloads;

  setUp(() {
    previousDownloads = FileDownloads.instance;
    FileDownloads.instance = FileDownloads(
      store: store,
      exportsDownloads: false,
      pickLocation: ({required fileName, required confirmButtonText}) async =>
          '/home/me/report.pdf',
      startDownload: ({
        required roomId,
        required fileSource,
        required destinationPath,
        required fileName,
        declaredSize,
      }) async => 'download:1',
    );
  });

  tearDown(() {
    FileDownloads.instance.clear();
    FileDownloads.instance = previousDownloads;
    store.clear();
  });

  testWidgets('a file download shows its progress again after leaving the '
      'room and coming back', (tester) async {
    await tester.pumpWidget(
      _app(
        fileMessageContentForTesting(roomId: _roomId, message: _fileMessage),
      ),
    );
    expect(find.text('PDF file · 4.0 MB'), findsOneWidget);
    expect(find.byIcon(Icons.download_outlined), findsOneWidget);

    await tester.tap(find.text('report.pdf'));
    await tester.pump();
    store.apply(
      _download(
        TransferPhase.downloading,
        transferred: 1024 * 1024,
        total: 4 * 1024 * 1024,
      ),
    );
    await tester.pump();

    expect(find.text('Downloading… · 1.0 MB of 4.0 MB'), findsOneWidget);
    expect(find.byTooltip('Cancel'), findsOneWidget);

    await tester.pumpWidget(_app(const Text('Another room')));
    store.apply(
      _download(
        TransferPhase.downloading,
        transferred: 3 * 1024 * 1024,
        total: 4 * 1024 * 1024,
      ),
    );
    await tester.pumpWidget(
      _app(
        fileMessageContentForTesting(roomId: _roomId, message: _fileMessage),
      ),
    );

    expect(find.text('Downloading… · 3.0 MB of 4.0 MB'), findsOneWidget);
    expect(find.byTooltip('Cancel'), findsOneWidget);
    final bar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(bar.value, 0.75);

    store.apply(_download(TransferPhase.completed));
    await tester.pump();

    expect(find.text('Saved'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    // The cancel button gives way to the saved mark over a short step.
    await tester.pump(Durations.short4);
    await tester.pump(const Duration(milliseconds: 1));
    expect(find.byTooltip('Cancel'), findsNothing);
  });

  testWidgets('a failed download offers to retry', (tester) async {
    await tester.pumpWidget(
      _app(
        fileMessageContentForTesting(roomId: _roomId, message: _fileMessage),
      ),
    );
    await tester.tap(find.text('report.pdf'));
    await tester.pump();
    store.apply(
      Transfer(
        id: 'download:1',
        direction: TransferDirection.download,
        roomId: _roomId,
        mediaSource: _source,
        fileName: 'report.pdf',
        phase: TransferPhase.failed,
        failure: TransferFailure.network,
        canRetry: true,
      ),
    );
    await tester.pump();

    expect(
      find.text('Download failed · No connection to the server'),
      findsOneWidget,
    );
    expect(find.byTooltip('Retry'), findsOneWidget);
    expect(find.byTooltip('Cancel'), findsNothing);
  });

  testWidgets('an uploading local echo shows its phase until it is sent', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(uploadProgressCaptionForTesting(transactionId: 'txn')),
    );
    expect(find.byType(LinearProgressIndicator), findsNothing);

    store.apply(_upload(TransferPhase.encrypting));
    await tester.pump();
    expect(find.text('Encrypting…'), findsOneWidget);
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      isNull,
    );

    await tester.pumpWidget(_app(const Text('Another room')));
    store.apply(
      _upload(TransferPhase.uploading, transferred: 512, total: 1024),
    );
    await tester.pumpWidget(
      _app(uploadProgressCaptionForTesting(transactionId: 'txn')),
    );

    expect(find.text('Uploading… · 512 B of 1.0 KB'), findsOneWidget);
    expect(find.byTooltip('Cancel'), findsOneWidget);

    store.apply(_upload(TransferPhase.completed));
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.byTooltip('Cancel'), findsNothing);
  });

  testWidgets('an upload the send queue retries stays visible and can be '
      'retried at once', (tester) async {
    await tester.pumpWidget(
      _app(uploadProgressCaptionForTesting(transactionId: 'txn')),
    );
    store.apply(
      const Transfer(
        id: 'upload:txn',
        direction: TransferDirection.upload,
        roomId: _roomId,
        transactionId: 'txn',
        fileName: 'holiday.png',
        phase: TransferPhase.failed,
        failure: TransferFailure.network,
        retriesAutomatically: true,
        canCancel: true,
        canRetry: true,
      ),
    );
    await tester.pump();

    expect(
      find.text('Upload interrupted, retrying automatically…'),
      findsOneWidget,
    );
    expect(find.byTooltip('Retry'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });
}
