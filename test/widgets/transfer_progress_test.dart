import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/transfer.dart';
import 'package:meteor/services/transfers.dart';
import 'package:meteor/widgets/transfer_progress.dart';
import 'package:meteor/widgets/transfers_button.dart';

Transfer _transfer({
  TransferDirection direction = TransferDirection.download,
  TransferPhase phase = TransferPhase.downloading,
  int transferred = 0,
  int? total,
  TransferFailure? failure,
  bool retriesAutomatically = false,
  bool? canCancel,
  bool canRetry = false,
  String id = 'download:1',
}) => Transfer(
  id: id,
  direction: direction,
  roomId: '!room:localhost',
  fileName: 'clip.mp4',
  phase: phase,
  transferredBytes: transferred,
  totalBytes: total,
  failure: failure,
  retriesAutomatically: retriesAutomatically,
  canCancel: canCancel ?? phase.isActive,
  canRetry: canRetry,
);

Widget _app(Widget child) => MaterialApp(
  locale: const Locale('en'),
  localizationsDelegates: appLocalizationsDelegates,
  supportedLocales: appSupportedLocales,
  home: Scaffold(body: child),
);

void main() {
  late AppLocalizations l10n;

  setUpAll(() async {
    l10n = await AppLocalizations.delegate.load(const Locale('en'));
  });

  group('status label', () {
    test('counts bytes against the total when it is known', () {
      expect(
        transferStatusLabel(
          l10n,
          _transfer(transferred: 1536 * 1024, total: 5 * 1024 * 1024),
        ),
        'Downloading… · 1.5 MB of 5.0 MB',
      );
    });

    test('counts bytes alone when the total is unknown', () {
      expect(
        transferStatusLabel(l10n, _transfer(transferred: 2048)),
        'Downloading… · 2.0 KB',
      );
      expect(transferStatusLabel(l10n, _transfer()), 'Downloading…');
    });

    test('names every phase', () {
      String label(TransferPhase phase, TransferDirection direction) =>
          transferStatusLabel(
            l10n,
            _transfer(phase: phase, direction: direction),
          );
      const up = TransferDirection.upload;
      const down = TransferDirection.download;

      expect(label(TransferPhase.preparing, up), 'Waiting to upload…');
      expect(label(TransferPhase.preparing, down), 'Starting download…');
      expect(label(TransferPhase.encrypting, up), 'Encrypting…');
      expect(label(TransferPhase.uploading, up), 'Uploading…');
      expect(label(TransferPhase.sending, up), 'Sending…');
      expect(label(TransferPhase.decrypting, down), 'Decrypting…');
      expect(label(TransferPhase.saving, down), 'Saving…');
      expect(label(TransferPhase.completed, up), 'Sent');
      expect(label(TransferPhase.completed, down), 'Saved');
      expect(label(TransferPhase.cancelled, down), 'Cancelled');
    });

    test('says why it failed, or that it retries by itself', () {
      expect(
        transferStatusLabel(
          l10n,
          _transfer(
            phase: TransferPhase.failed,
            failure: TransferFailure.decryption,
          ),
        ),
        'Download failed · The file is damaged or could not be decrypted',
      );
      expect(
        transferStatusLabel(
          l10n,
          _transfer(
            direction: TransferDirection.upload,
            phase: TransferPhase.failed,
            failure: TransferFailure.network,
            retriesAutomatically: true,
          ),
        ),
        'Upload interrupted, retrying automatically…',
      );
    });
  });

  group('progress bar', () {
    testWidgets('fills while the size is known', (tester) async {
      await tester.pumpWidget(
        _app(
          TransferProgressBar(transfer: _transfer(transferred: 1, total: 4)),
        ),
      );

      final bar = tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator),
      );
      expect(bar.value, 0.25);
    });

    testWidgets('runs indeterminately otherwise', (tester) async {
      await tester.pumpWidget(
        _app(
          TransferProgressBar(
            transfer: _transfer(
              direction: TransferDirection.upload,
              phase: TransferPhase.encrypting,
              total: 4,
            ),
          ),
        ),
      );

      final bar = tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator),
      );
      expect(bar.value, isNull);
    });
  });

  group('action button', () {
    Future<List<String>> press(WidgetTester tester, Transfer transfer) async {
      final pressed = <String>[];
      await tester.pumpWidget(
        _app(
          TransferActionButton(
            transfer: transfer,
            onCancel: () => pressed.add('cancel'),
            onRetry: () => pressed.add('retry'),
          ),
        ),
      );
      final button = find.byType(IconButton);
      if (button.evaluate().isNotEmpty) {
        await tester.tap(button);
      }
      return pressed;
    }

    testWidgets('cancels a running transfer', (tester) async {
      expect(await press(tester, _transfer()), ['cancel']);
    });

    testWidgets('retries a failed one, even an upload that can also be '
        'cancelled', (tester) async {
      expect(
        await press(
          tester,
          _transfer(
            direction: TransferDirection.upload,
            phase: TransferPhase.failed,
            canCancel: true,
            canRetry: true,
          ),
        ),
        ['retry'],
      );
    });

    testWidgets('retries a cancelled one that can be', (tester) async {
      expect(
        await press(
          tester,
          _transfer(phase: TransferPhase.cancelled, canRetry: true),
        ),
        ['retry'],
      );
    });

    testWidgets('offers nothing once it is done', (tester) async {
      expect(
        await press(tester, _transfer(phase: TransferPhase.completed)),
        isEmpty,
      );
      expect(
        await press(tester, _transfer(phase: TransferPhase.cancelled)),
        isEmpty,
      );
    });
  });

  group('transfers button', () {
    testWidgets('appears with transfers and counts the running ones', (
      tester,
    ) async {
      final store = TransferStore.forTesting();
      await tester.pumpWidget(_app(TransfersButton(store: store)));
      expect(find.byType(IconButton), findsNothing);

      store
        ..apply(_transfer(id: 'download:1', transferred: 1, total: 2))
        ..apply(_transfer(id: 'download:2', phase: TransferPhase.completed));
      await tester.pump();

      expect(find.byType(IconButton), findsOneWidget);
      expect(find.text('1'), findsOneWidget);

      await tester.tap(find.byType(IconButton));
      await tester.pumpAndSettle();

      expect(find.text('Transfers'), findsOneWidget);
      expect(find.text('Downloading… · 1 B of 2 B'), findsOneWidget);
      expect(find.text('Saved'), findsOneWidget);
      expect(find.text('Clear finished'), findsOneWidget);
    });
  });
}
