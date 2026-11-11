import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/attachments/file_transfer.dart';
import 'package:meteor/services/attachments/pending_attachment.dart';
import 'package:meteor_files/meteor_files.dart';

void main() {
  group('parseFileUriList', () {
    test('reads local file URIs, skipping comments and blank lines', () {
      final list = parseFileUriList(
        '# copied from Files\r\n'
        'file:///home/me/a.png\r\n'
        '\r\n'
        'file:///home/me/My%20Notes.txt\r\n',
      );
      expect(list.paths, ['/home/me/a.png', '/home/me/My Notes.txt']);
      expect(list.otherUris, 0);
    });

    test('accepts the local host and decodes non-ASCII names', () {
      final list = parseFileUriList(
        'file://localhost/tmp/x.pdf\n'
        'file:///tmp/%E6%88%AA%E5%9B%BE.png\n',
      );
      expect(list.paths, ['/tmp/x.pdf', '/tmp/截图.png']);
    });

    test('counts remote and non-file URIs instead of reading them', () {
      final list = parseFileUriList(
        'https://example.org/a.png\n'
        'smb://nas/share/b.txt\n'
        'file://otherhost/c.txt\n'
        'not a uri at all %%%\n',
      );
      expect(list.paths, isEmpty);
      expect(list.otherUris, 4);
    });

    test('lists a file named twice only once', () {
      final list = parseFileUriList('file:///a\nfile:///a\n');
      expect(list.paths, ['/a']);
    });
  });

  group('resolveTransferPaths', () {
    test('prefers document portal paths over the source paths', () {
      final resolved = resolveTransferPaths(
        const TransferredFiles(
          portalPaths: ['/run/user/1000/doc/abc/a.png'],
          uriList: 'file:///home/me/a.png',
        ),
      );
      expect(resolved.paths, ['/run/user/1000/doc/abc/a.png']);
      expect(resolved.viaPortal, isTrue);
      expect(resolved.failure, isNull);
    });

    test('falls back to the uri-list when the portal failed', () {
      final resolved = resolveTransferPaths(
        const TransferredFiles(
          portalFailure: PortalFailure.failed,
          uriList: 'file:///home/me/a.png',
        ),
      );
      expect(resolved.paths, ['/home/me/a.png']);
      expect(resolved.viaPortal, isFalse);
    });

    test('takes the paths the system names directly', () {
      final resolved = resolveTransferPaths(
        const TransferredFiles(paths: [r'C:\Users\me\a.png']),
      );
      expect(resolved.paths, [r'C:\Users\me\a.png']);
      expect(resolved.viaPortal, isFalse);
      expect(resolved.failure, isNull);
    });

    test('reports a portal failure with nothing to fall back to', () {
      final resolved = resolveTransferPaths(
        const TransferredFiles(portalFailure: PortalFailure.unavailable),
      );
      expect(resolved.paths, isEmpty);
      expect(resolved.failure, AttachmentProblem.portalFailed);
      expect(resolved.isEmpty, isFalse);
    });

    test('is empty when only web links were offered', () {
      final resolved = resolveTransferPaths(
        const TransferredFiles(uriList: 'https://example.org/\n'),
      );
      expect(resolved.isEmpty, isTrue);
    });
  });

  test('recognizes document portal paths', () {
    const environment = AttachmentEnvironment(
      isFlatpak: true,
      runtimeDirectory: '/custom/runtime',
    );
    expect(
      environment.isDocumentPortalPath('/run/user/1000/doc/4f2a/a.png'),
      isTrue,
    );
    expect(
      environment.isDocumentPortalPath('/custom/runtime/doc/4f2a/a.png'),
      isTrue,
    );
    expect(environment.isDocumentPortalPath('/run/user/1000/a.png'), isFalse);
    expect(environment.isDocumentPortalPath('/home/me/doc/a.png'), isFalse);
  });

  group('inspectAttachmentPath', () {
    late Directory directory;
    const host = AttachmentEnvironment(isFlatpak: false);
    const sandbox = AttachmentEnvironment(isFlatpak: true);

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('meteor-attach-test');
    });

    tearDown(() async {
      await directory.delete(recursive: true);
    });

    test('describes a readable file', () async {
      final file = File('${directory.path}/photo.PNG')
        ..writeAsBytesSync([1, 2, 3]);
      final attachment = await inspectAttachmentPath(
        file.path,
        environment: host,
      );
      expect(attachment.problem, isNull);
      expect(attachment.name, 'photo.PNG');
      expect(attachment.mimeType, 'image/png');
      expect(attachment.isImage, isTrue);
      expect(attachment.size, 3);
      expect((attachment.data as AttachmentFile).path, file.path);
    });

    test('keeps the MIME type the source named', () async {
      final file = File('${directory.path}/data')..writeAsStringSync('x');
      final attachment = await inspectAttachmentPath(
        file.path,
        mimeType: 'application/x-custom',
        environment: host,
      );
      expect(attachment.mimeType, 'application/x-custom');
      expect(attachment.isImage, isFalse);
    });

    test('refuses folders and empty files', () async {
      final empty = File('${directory.path}/empty.txt')..createSync();
      expect(
        (await inspectAttachmentPath(
          directory.path,
          environment: host,
        )).problem,
        AttachmentProblem.folder,
      );
      expect(
        (await inspectAttachmentPath(empty.path, environment: host)).problem,
        AttachmentProblem.empty,
      );
    });

    test('explains a missing path by where it came from', () async {
      final missing = '${directory.path}/gone.txt';
      expect(
        (await inspectAttachmentPath(missing, environment: host)).problem,
        AttachmentProblem.missing,
      );
      expect(
        (await inspectAttachmentPath(missing, environment: sandbox)).problem,
        AttachmentProblem.notShared,
      );
      expect(
        (await inspectAttachmentPath(
          missing,
          portalFailed: true,
          environment: sandbox,
        )).problem,
        AttachmentProblem.portalFailed,
      );
      expect(
        (await inspectAttachmentPath(
          '/run/user/1000/doc/deadbeef/gone.txt',
          environment: sandbox,
        )).problem,
        AttachmentProblem.staleReference,
      );
    });

    test('reports a file it may not read', () async {
      final file = File('${directory.path}/secret.txt')..writeAsStringSync('x');
      await Process.run('chmod', ['000', file.path]);
      final attachment = await inspectAttachmentPath(
        file.path,
        environment: host,
      );
      await Process.run('chmod', ['600', file.path]);
      expect(attachment.problem, AttachmentProblem.permissionDenied);
      expect(attachment.isSendable, isFalse);
    }, skip: Platform.isWindows || _isRoot ? 'root reads any file' : false);

    test('inspects every file of a transfer', () async {
      final file = File('${directory.path}/a.txt')..writeAsStringSync('x');
      final attachments = await inspectTransferredFiles(
        TransferredFiles(
          uriList: '${Uri.file(file.path)}\n${Uri.file('/nope/b.txt')}\n',
        ),
        environment: host,
      );
      expect(attachments.map((a) => a.name), ['a.txt', 'b.txt']);
      expect(attachments.map((a) => a.problem), [
        null,
        AttachmentProblem.missing,
      ]);

      final failed = await inspectTransferredFiles(
        const TransferredFiles(portalFailure: PortalFailure.failed),
        environment: sandbox,
      );
      expect(failed.single.problem, AttachmentProblem.portalFailed);
    });

    test('copies the platform made of a transfer are sent as temporary, and '
        'what it could not copy is told by why', () async {
      final file = File('${directory.path}/a.txt')..writeAsStringSync('x');
      final copied = TransferredFiles(
        paths: [file.path],
        temporaryDirectory: directory.path,
        failures: const [
          FileTransferFailure('b.pdf', FileTransferError.permissionDenied),
          FileTransferFailure('c.txt', FileTransferError.missing),
          FileTransferFailure('d.png', FileTransferError.unreadable),
        ],
      );
      final attachments = await inspectTransferredFiles(
        copied,
        environment: host,
      );
      expect((attachments.first.data as AttachmentFile).isTemporary, isTrue);
      expect(attachments.skip(1).map((a) => (a.name, a.problem)), [
        ('b.pdf', AttachmentProblem.permissionDenied),
        ('c.txt', AttachmentProblem.missing),
        ('d.png', AttachmentProblem.unreadable),
      ]);
      expect(offersAttachments(copied), isTrue);

      final original = await inspectTransferredFiles(
        TransferredFiles(paths: [file.path]),
        environment: host,
      );
      expect((original.single.data as AttachmentFile).isTemporary, isFalse);
      expect(
        offersAttachments(
          const TransferredFiles(
            failures: [FileTransferFailure('b', FileTransferError.missing)],
          ),
        ),
        isTrue,
      );
      expect(offersAttachments(const TransferredFiles()), isFalse);
    });
  });
}

final bool _isRoot =
    !Platform.isWindows &&
    (Process.runSync('id', ['-u']).stdout as String).trim() == '0';
