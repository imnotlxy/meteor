import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/transfer.dart';
import 'package:meteor/services/file_downloads.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/transfers.dart';

import '../support/fake_native.dart';

const _roomId = '!room:localhost';
const _source = 'mxc://localhost/clip';

Transfer _download(
  TransferPhase phase, {
  String id = 'download:1',
  int transferred = 0,
  int? total,
  bool canRetry = false,
}) => Transfer(
  id: id,
  direction: TransferDirection.download,
  roomId: _roomId,
  mediaSource: _source,
  fileName: 'clip.mp4',
  phase: phase,
  transferredBytes: transferred,
  totalBytes: total,
  canCancel: phase.isActive,
  canRetry: canRetry,
);

/// The transfer commands sent, each as its name and transfer id.
List<String> _transfers(FakeNative native) => [
  for (final command in native.commands)
    '${command.name} ${command.args['transferId']}',
];

void main() {
  late TransferStore store;
  late FakeNative native;
  late Directory temporary;
  late List<String> destinations;
  late List<String> exported;
  late Future<String?> Function() pickLocation;
  late Future<Directory> Function() temporaryDirectory;
  late Future<bool> Function() exportOutcome;
  String? pickedLocation;
  bool exportSaves = true;

  FileDownloads downloads({required bool exports}) => FileDownloads(
    store: store,
    exportsDownloads: exports,
    temporaryDirectory: () => temporaryDirectory(),
    pickLocation: ({required fileName, required confirmButtonText}) =>
        pickLocation(),
    startDownload:
        ({
          required roomId,
          required fileSource,
          required destinationPath,
          required fileName,
          declaredSize,
        }) async {
          destinations.add(destinationPath);
          return 'download:${destinations.length}';
        },
    export:
        ({required sourcePath, required fileName, required mimeType}) async {
          exported.add(File(sourcePath).readAsStringSync());
          return exportOutcome();
        },
  );

  void noop() {}

  FileDownload unlistened(FileDownloads downloads) => downloads.of(
    roomId: _roomId,
    source: _source,
    fileName: 'clip.mp4',
    mimeType: 'video/mp4',
  );

  /// Listened to, as the message showing it does.
  FileDownload of(FileDownloads downloads) =>
      unlistened(downloads)..addListener(noop);

  /// An export ends by deleting its temporary file, real file I/O that can
  /// take longer than any fixed number of event-queue turns.
  Future<void> exportEnded(FileDownload download) async {
    while (download.stage == FileDownloadStage.exporting) {
      final changed = Completer<void>();
      void complete() {
        if (!changed.isCompleted) {
          changed.complete();
        }
      }

      download.addListener(complete);
      await changed.future;
      download.removeListener(complete);
    }
    await pumpEventQueue();
  }

  setUp(() {
    store = TransferStore.forTesting();
    native = FakeNative(responses: {'transfer_cancel': true});
    MeteorNative.instanceForTesting = native;
    temporary = Directory.systemTemp.createTempSync('meteor-downloads-test');
    destinations = [];
    exported = [];
    pickedLocation = '/home/me/clip.mp4';
    exportSaves = true;
    pickLocation = () async => pickedLocation;
    temporaryDirectory = () async => temporary;
    exportOutcome = () async => exportSaves;
  });

  tearDown(() {
    MeteorNative.instanceForTesting = null;
    temporary.deleteSync(recursive: true);
  });

  test('closing the save dialog leaves the file unsaved', () async {
    pickedLocation = null;
    final download = of(downloads(exports: false));

    await download.start(confirmButtonText: 'Save');

    expect(download.stage, FileDownloadStage.notSaved);
    expect(destinations, isEmpty);
  });

  test('follows its transfer until the file is saved', () async {
    final download = of(downloads(exports: false));

    await download.start(confirmButtonText: 'Save');
    expect(destinations, ['/home/me/clip.mp4']);
    expect(download.stage, FileDownloadStage.transferring);

    store.apply(
      _download(TransferPhase.downloading, transferred: 5, total: 10),
    );
    expect(download.transfer?.fraction, 0.5);
    expect(download.isBusy, isTrue);
    expect(download.isSaved, isFalse);

    store.apply(
      _download(TransferPhase.decrypting, transferred: 10, total: 10),
    );
    expect(download.isSaved, isFalse);

    store.apply(_download(TransferPhase.completed));
    expect(download.isSaved, isTrue);
    expect(download.isBusy, isFalse);
  });

  test('cancels and retries through its transfer', () async {
    final download = of(downloads(exports: false));
    await download.start(confirmButtonText: 'Save');
    store.apply(_download(TransferPhase.downloading));

    await download.cancel();
    store.apply(_download(TransferPhase.cancelled, canRetry: true));
    await download.retry();

    expect(_transfers(native), [
      'transfer_cancel download:1',
      'transfer_retry download:1',
    ]);
  });

  test('stays the same download for the same file', () async {
    final owner = downloads(exports: false);
    final first = of(owner);
    await first.start(confirmButtonText: 'Save');
    store.apply(_download(TransferPhase.downloading, transferred: 1, total: 4));

    expect(identical(of(owner), first), isTrue);
    expect(of(owner).transfer?.transferredBytes, 1);
  });

  test('picks up a transfer that is already running', () {
    store.apply(_download(TransferPhase.downloading, transferred: 3, total: 4));

    final download = of(downloads(exports: false));

    expect(download.stage, FileDownloadStage.transferring);
    expect(download.transfer?.transferredBytes, 3);
  });

  test('goes back to idle when its transfer is dismissed', () async {
    final download = of(downloads(exports: false));
    await download.start(confirmButtonText: 'Save');
    store.apply(_download(TransferPhase.cancelled));

    store.remove('download:1');

    expect(download.stage, FileDownloadStage.idle);
    expect(download.transfer, isNull);
  });

  test('exports a mobile download once it completes, then removes the '
      'temporary file', () async {
    final download = of(downloads(exports: true));
    await download.start(confirmButtonText: 'Save');
    final path = destinations.single;
    expect(path, startsWith(temporary.path));
    File(path).writeAsStringSync('video');

    store.apply(_download(TransferPhase.saving, transferred: 5, total: 5));
    expect(exported, isEmpty);

    store.apply(_download(TransferPhase.completed));
    await exportEnded(download);

    expect(exported, ['video']);
    expect(download.stage, FileDownloadStage.exported);
    expect(File(path).existsSync(), isFalse);
    expect(File(path).parent.existsSync(), isFalse);
  });

  test('a declined export leaves the file unsaved', () async {
    exportSaves = false;
    final download = of(downloads(exports: true));
    await download.start(confirmButtonText: 'Save');
    File(destinations.single).writeAsStringSync('video');

    store.apply(_download(TransferPhase.completed));
    await exportEnded(download);

    expect(download.stage, FileDownloadStage.notSaved);
    expect(File(destinations.single).existsSync(), isFalse);
  });

  group('letting go', () {
    test('a file looked up but never shown is let go of', () async {
      final owner = downloads(exports: false);
      unlistened(owner);
      expect(owner.count, 1);

      await pumpEventQueue();

      expect(owner.count, 0);
      expect(store.watchedCount, 0);
    });

    test('a download is kept while it runs, let go of once it ends unseen, '
        'and shows its result when looked up again', () async {
      final owner = downloads(exports: false);
      final download = of(owner);
      await download.start(confirmButtonText: 'Save');
      store.apply(_download(TransferPhase.downloading, total: 4));

      download.removeListener(noop);
      expect(owner.count, 1, reason: 'still downloading');

      store.apply(_download(TransferPhase.completed, total: 4));
      expect(owner.count, 0);
      expect(store.watchedCount, 0);

      final again = of(owner);
      expect(identical(again, download), isFalse);
      expect(again.stage, FileDownloadStage.transferring);
      expect(again.isSaved, isTrue);
    });

    test('a let go download catches up when it is listened to again', () async {
      final owner = downloads(exports: false);
      final download = of(owner);
      await download.start(confirmButtonText: 'Save');
      store.apply(_download(TransferPhase.cancelled, canRetry: true));
      download.removeListener(noop);
      expect(owner.count, 0);

      store.apply(_download(TransferPhase.downloading, total: 4));
      download.addListener(noop);

      expect(identical(unlistened(owner), download), isTrue);
      expect(download.transfer?.phase, TransferPhase.downloading);
    });

    test('watchers are only kept while listened to', () {
      final watcher = store.watchUpload('txn');
      void listener() {}
      watcher.addListener(listener);
      expect(store.watchedCount, 1);

      watcher.removeListener(listener);
      expect(store.watchedCount, 0);

      store.apply(
        const Transfer(
          id: 'upload:txn',
          direction: TransferDirection.upload,
          roomId: _roomId,
          transactionId: 'txn',
          fileName: 'a.png',
          phase: TransferPhase.uploading,
        ),
      );
      watcher.addListener(listener);
      expect(watcher.value?.phase, TransferPhase.uploading);
      watcher.removeListener(listener);
    });

    test('signing out forgets every download and transfer', () async {
      final owner = downloads(exports: false);
      final download = of(owner);
      await download.start(confirmButtonText: 'Save');
      store.apply(_download(TransferPhase.downloading));

      owner.dispose();
      store.end();

      expect(owner.count, 0);
      expect(store.transfers, isEmpty);
      expect(unlistened(owner).transfer, isNull);
    });
  });

  group('mobile export', () {
    test('the transfer list shows the download as saving until the export '
        'is done', () async {
      final exporting = Completer<bool>();
      exportOutcome = () => exporting.future;
      final download = of(downloads(exports: true));
      await download.start(confirmButtonText: 'Save');
      File(destinations.single).writeAsStringSync('video');

      store.apply(_download(TransferPhase.completed));
      await pumpEventQueue();
      expect(download.stage, FileDownloadStage.exporting);
      expect(store.transfers.single.phase, TransferPhase.saving);
      expect(store.activeCount, 1);
      await store.dismissFinished();
      expect(_transfers(native), isEmpty);

      exporting.complete(true);
      await exportEnded(download);
      expect(store.transfers.single.phase, TransferPhase.completed);
    });

    test(
      'a declined export removes the download from the transfer list',
      () async {
        exportSaves = false;
        final download = of(downloads(exports: true));
        await download.start(confirmButtonText: 'Save');
        File(destinations.single).writeAsStringSync('video');

        store.apply(_download(TransferPhase.completed));
        await exportEnded(download);

        expect(download.stage, FileDownloadStage.notSaved);
        expect(_transfers(native), ['transfer_dismiss download:1']);
        expect(store.transfers, isEmpty);
        expect(download.isBusy, isFalse);
      },
    );

    test(
      'a failed export shows as failed and saving again downloads anew',
      () async {
        exportOutcome = () async => throw PlatformException(code: 'failed');
        final download = of(downloads(exports: true));
        await download.start(confirmButtonText: 'Save');
        File(destinations.single).writeAsStringSync('video');

        store.apply(_download(TransferPhase.completed));
        await exportEnded(download);

        expect(download.stage, FileDownloadStage.exportFailed);
        final failed = store.transfers.single;
        expect(failed.phase, TransferPhase.failed);
        expect(failed.canRetry, isTrue);
        expect(failed.isFinished, isTrue);

        exportOutcome = () async => true;
        await store.retry(failed.id);

        expect(_transfers(native), ['transfer_dismiss download:1']);
        expect(destinations, hasLength(2));
        expect(download.stage, FileDownloadStage.transferring);
        File(destinations.last).writeAsStringSync('video');
        store.apply(_download(TransferPhase.completed, id: 'download:2'));
        await exportEnded(download);
        expect(download.stage, FileDownloadStage.exported);
      },
    );
  });

  test('the files two sessions save under the same name on a phone never '
      'share a path, and what the first session leaves takes nothing of the '
      'second', () async {
    final first = downloads(exports: true);
    await of(first).start(confirmButtonText: 'Save');
    // The next session starts while the first one's file is still there.
    final second = downloads(exports: true);
    final saving = of(second);
    await saving.start(confirmButtonText: 'Save');

    expect(destinations, hasLength(2));
    expect(destinations.toSet(), hasLength(2));
    File(destinations.last).writeAsStringSync('of the second');

    first.dispose();
    await pumpEventQueue();
    while (File(destinations.first).parent.existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }

    expect(File(destinations.last).readAsStringSync(), 'of the second');
    second.dispose();
  });

  group('signing out while choosing where to save', () {
    test('a location chosen afterwards starts nothing', () async {
      final choosing = Completer<String?>();
      pickLocation = () => choosing.future;
      final owner = downloads(exports: false);
      final download = of(owner);
      final started = download.start(confirmButtonText: 'Save');
      await pumpEventQueue();

      owner.dispose();
      choosing.complete('/home/me/clip.mp4');
      await started;

      expect(destinations, isEmpty);
    });

    test('a temporary folder made afterwards is removed again', () async {
      final preparing = Completer<Directory>();
      temporaryDirectory = () => preparing.future;
      final owner = downloads(exports: true);
      final download = of(owner);
      final started = download.start(confirmButtonText: 'Save');
      await pumpEventQueue();

      owner.dispose();
      preparing.complete(temporary);
      await started;

      expect(destinations, isEmpty);
      final folder = Directory('${temporary.path}/meteor-downloads');
      expect(
        folder.existsSync() ? folder.listSync() : const <FileSystemEntity>[],
        isEmpty,
      );
    });
  });
}
