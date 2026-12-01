import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/models/transfer.dart';
import 'package:meteor/services/native/hub.dart';

/// Locks in the fallback of every enum the app decodes leniently: a value it
/// does not know must never break a list or a timeline.
void main() {
  const unheardOf = 'somethingNew';

  group('falls back on a value it does not know', () {
    test('room event kind', () {
      final event = RoomEvent.fromJson({
        'kind': unheardOf,
        'senderName': 'Alice',
        'senderIsMe': false,
        'targetIsMe': false,
      });

      expect(event.kind, RoomEventKind.unknown);
    });

    test('message preview type', () {
      final preview = MessagePreview.fromJson({'type': unheardOf});

      expect(preview.type, MessagePreviewType.unknown);
    });

    test('sync state', () {
      expect(SyncState.fromJson(unheardOf), SyncState.updating);
    });

    test('send state', () {
      expect(ChatMessageSendState.fromJsonOrNull(unheardOf), isNull);
      expect(ChatMessageSendState.fromJsonOrNull(null), isNull);
    });

    test('reply status', () {
      final details = ChatReplyDetails.fromJson({'status': unheardOf});

      expect(details.status, ChatReplyStatus.unavailable);
    });

    test('hub error code', () {
      expect(HubErrorCode.fromJson(unheardOf), HubErrorCode.unknown);
      expect(HubErrorCode.fromJson(null), HubErrorCode.unknown);
    });

    test('room key download status', () {
      expect(
        RoomKeyDownloadStatus.fromJson(unheardOf),
        RoomKeyDownloadStatus.failed,
      );
      expect(
        RoomKeyDownloadStatus.fromJson(null),
        RoomKeyDownloadStatus.failed,
      );
    });

    test('transfer failure, which may also be absent', () {
      Map<String, Object?> transfer(String? failure) => {
        'id': 't',
        'direction': 'upload',
        'roomId': '!room:localhost',
        'fileName': 'file',
        'phase': 'failed',
        'transferredBytes': 0,
        'failure': failure,
        'retriesAutomatically': false,
        'canCancel': false,
        'canRetry': false,
      };

      expect(
        Transfer.fromJson(transfer(unheardOf)).failure,
        TransferFailure.unknown,
      );
      expect(Transfer.fromJson(transfer(null)).failure, isNull);
    });
  });

  test('an enum mirroring a closed Rust enum fails on an unknown name', () {
    expect(
      () => enumFromJson(HubErrorCode.values, unheardOf),
      throwsStateError,
    );
  });

  test('known values decode to themselves', () {
    expect(SyncState.fromJson('idle'), SyncState.idle);
    expect(SyncState.fromJson('connecting'), SyncState.connecting);
    expect(
      ChatMessageSendState.fromJson('waiting'),
      ChatMessageSendState.waiting,
    );
    expect(
      ChatReplyDetails.fromJson({'status': 'awaitingTimeline'}).status,
      ChatReplyStatus.awaitingTimeline,
    );
    expect(HubErrorCode.fromJson('notFound'), HubErrorCode.notFound);
  });
}
