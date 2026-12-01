import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/account_profile.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/composer_draft.dart';
import 'package:meteor/models/event_source.dart';
import 'package:meteor/models/identity_warning.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/message_document.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/models/message_search_filter.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/models/room_thread.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/models/timeline_lifecycle.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/services/native/generated/event_names.g.dart';
import 'package:meteor/services/push/push_notification_content.dart';

/// Holds the models Dart still reads and writes by hand to what crosses
/// between Rust and Dart, which nothing generates for them. The two sides
/// share committed samples, see `native/meteor-dto/src/contract_tests.rs`:
/// what Rust sends of each type, which this reads with the hand-written
/// `fromJson`, and what the hand-written `toJson` sends, which this writes
/// and Rust reads. `UPDATE_FFI_CONTRACT=1` writes the latter anew.
const _fromRustPath = 'native/meteor-dto/src/fixtures/contract_from_rust.json';
const _fromDartPath = 'native/meteor-dto/src/fixtures/contract_from_dart.json';

/// Which keys a decoder asked a sample for, by where they are in it.
class _Lookups {
  final found = <String>{};
  final missed = <String>{};
}

/// A JSON object that notes every key it is asked for, and hands out the
/// objects in it as such again.
class _Noting extends MapBase<String, Object?> {
  _Noting(this._json, this._path, this._lookups);

  final JsonMap _json;
  final String _path;
  final _Lookups _lookups;

  static Object? _noting(Object? value, String path, _Lookups lookups) =>
      switch (value) {
        final Map<String, Object?> json => _Noting(json, path, lookups),
        final List<Object?> items => [
          for (final item in items) _noting(item, '$path[]', lookups),
        ],
        _ => value,
      };

  void _note(Object? key) =>
      (_json.containsKey(key) ? _lookups.found : _lookups.missed).add(
        '$_path.$key',
      );

  @override
  Object? operator [](Object? key) {
    _note(key);
    return _noting(_json[key], '$_path.$key', _lookups);
  }

  @override
  bool containsKey(Object? key) {
    _note(key);
    return _json.containsKey(key);
  }

  @override
  Iterable<String> get keys => _json.keys;

  @override
  void operator []=(String key, Object? value) => throw UnsupportedError('');

  @override
  void clear() => throw UnsupportedError('');

  @override
  Object? remove(Object? key) => throw UnsupportedError('');
}

/// Every key of the sample, by where it is in it.
Set<String> _keysOf(Object? value, String path) => switch (value) {
  final Map<String, Object?> json => {
    for (final MapEntry(:key, :value) in json.entries) ...{
      '$path.$key',
      ..._keysOf(value, '$path.$key'),
    },
  },
  final List<Object?> items => {
    for (final item in items) ..._keysOf(item, '$path[]'),
  },
  _ => const {},
};

/// How Dart reads one of the types, and what the sample has to come out as.
class _Reader {
  const _Reader(this.read, {this.passesOver = const {}});

  /// Decodes the sample and checks what it was read as against it.
  final void Function(JsonMap sample) read;

  /// The keys Rust sends that Dart has no use for, by where they are.
  final Set<String> passesOver;
}

/// `RoomEventData.target_id` is for tools, which go by user ids: the app
/// shows the name.
const _targetId = 'targetId';

String _tag(JsonMap sample, String tag) => sample[tag]! as String;

final _readers = <String, _Reader>{
  'AddRoomsToSpaceData': _Reader((sample) {
    final result = AddRoomsToSpaceResult.fromJson(sample);
    expect(result.addedRoomIds, sample['addedRoomIds']);
    expect(result.failedRoomIds, sample['failedRoomIds']);
    expect(result.error == null, result.failedRoomIds.isEmpty);
  }),
  'ChatReplyDetailsData': _Reader((sample) {
    final details = ChatReplyDetails.fromJson(sample);
    expect(details.status.name, _tag(sample, 'status'));
    expect(details.preview == null, sample['preview'] == null);
  }),
  'ChatSendFailureData': _Reader((sample) {
    final failure = ChatSendFailure.fromJson(sample);
    expect(failure, isA<ChatSendFailureIdentityChanged>());
    expect(_tag(sample, 'kind'), 'verifiedIdentityChanged');
  }),
  'ChatSpoilerData': _Reader((sample) {
    expect(ChatSpoiler.fromJsonOrNull(sample)?.reason, sample['reason']);
  }),
  'ComposerDraftTargetData': _Reader((sample) {
    final target = ComposerDraftTarget.fromJson(sample)!;
    expect(target.kind.name, _tag(sample, 'kind'));
    expect(target.toJson(), sample);
  }),
  'DecryptionFailureData': _Reader((sample) {
    final failure = DecryptionFailure.fromJson(sample);
    final kind = _tag(sample, 'kind');
    switch (kind) {
      case 'missingKey':
        expect(failure, isA<MissingKeyFailure>());
        expect((failure as MissingKeyFailure).sessionId, sample['sessionId']);
      case 'withheld':
        expect(failure, isA<WithheldKeyFailure>());
        expect((failure as WithheldKeyFailure).code, sample['code']);
      default:
        expect(failure, isA<OtherDecryptionFailure>());
        expect((failure as OtherDecryptionFailure).kind.name, kind);
    }
  }),
  'MessageContent': _Reader((sample) {
    final content = MessageContent.fromJson(sample);
    final kind = _tag(sample, 'kind');
    // A kind this build does not know reads as text, so a kind of Rust that
    // Dart was not taught would pass for one unseen.
    final read = switch (content) {
      TextContent(:final kind) => kind.name,
      ImageContent() => 'image',
      StickerContent() => 'sticker',
      VideoContent() => 'video',
      AudioContent(:final isVoiceMessage) => isVoiceMessage ? 'voice' : 'audio',
      FileContent() => 'file',
      PollContent() => 'poll',
      CallContent() => 'call',
      RoomEventContent() => 'roomEvent',
      RedactedContent() => 'redacted',
      UndecryptableContent() => 'unableToDecrypt',
    };
    expect(read, kind);
  }, passesOver: {'MessageContent.event.$_targetId'}),
  'MessageDocumentData': _Reader((sample) {
    final document = MessageDocumentData.fromJson(sample);
    expect(document.blocks, hasLength((sample['blocks']! as List).length));
    expect(
      document.styles,
      hasLength((sample['styles'] as List?)?.length ?? 0),
    );
    expect(document.strings, sample['strings'] ?? isEmpty);
    final blocks = sample['blocks']! as List;
    if (blocks.isEmpty) return;
    final markup = (document.blocks.first as MessageTextBlock).markup;
    final sent = (blocks.first as JsonMap)['text']! as JsonMap;
    expect(markup.text, sent['text']);
    expect(markup.runs, hasLength((sent['runs']! as List).length));
  }),
  'MessageEmoteDocumentData': _Reader((sample) {
    final emote = MessageEmoteDocumentData.fromJson(sample);
    expect(emote.joinsText, sample['joinsText']);
    expect(
      emote.document.blocks,
      hasLength(((sample['document']! as JsonMap)['blocks']! as List).length),
    );
  }),
  'MessagePreviewData': _Reader((sample) {
    final preview = MessagePreview.fromJson(sample);
    expect(preview.type.name, _tag(sample, 'type'));
    expect(preview.type, isNot(MessagePreviewType.unknown));
  }, passesOver: {'MessagePreviewData.event.$_targetId'}),
  'PreviewTextSpanData': _Reader((sample) {
    final span = PreviewTextSpan.fromJson(sample);
    switch (_tag(sample, 'type')) {
      case 'text':
        expect(span.emoticonUrl, isNull);
        expect(span.text, sample['text']);
      case 'emoticon':
        expect(span.emoticonUrl, sample['url']);
        expect(span.text, sample['shortcode']);
      case final type:
        fail('Dart tells no $type span from a text');
    }
  }),
  'PushNotificationData': _Reader((sample) {
    final content = PushNotificationContent.fromJson(sample);
    expect(content.status.name, sample['status']);
    expect(content.roomId, sample['roomId']);
    expect(content.title, sample['title']);
    expect(content.body, sample['body']);
    expect(content.ringing == null, sample['ringing'] == null);
  }),
  'RoomEventData': _Reader((sample) {
    final event = RoomEvent.fromJson(sample);
    expect(event.kind.name, _tag(sample, 'kind'));
    expect(event.senderName, sample['senderName']);
    expect(event.targetName, sample['targetName']);
    expect(event.value, sample['value']);
    expect(event.previousValue, sample['previousValue']);
  }, passesOver: {'RoomEventData.$_targetId'}),
  'RoomThreadData': _Reader((sample) {
    final thread = RoomThread.fromJson(sample);
    expect(thread.root.eventId, (sample['root']! as JsonMap)['eventId']);
    expect(thread.summary.replyCount, sample['numReplies']);
  }),
  'TimelineHistoryGap': _Reader((sample) {
    final gap = TimelineLifecycle.fromEvent(
      HubEventNames.timelineHistoryGap,
      sample,
    );
    expect(gap, isA<TimelineHistoryGap>());
    expect(gap.timelineKey, sample['timelineKey']);
    expect((gap as TimelineHistoryGap).filled, sample['filled']);
    expect(gap.reachedStart, sample['reachedStart']);
  }),
  'UserIdentitiesChangedData': _Reader((sample) {
    final changed = UserIdentitiesChanged.fromJson(sample);
    expect(changed.userIds, (sample['userIds']! as List<Object?>).toSet());
    expect(changed.ownIdentityChanged, sample['ownIdentityChanged']);
  }),
  'VerificationQrCodeData': _Reader((sample) {
    final code = VerificationQrCode.fromJson(sample);
    expect(code.size, sample['size']);
    expect(code.modules, hasLength((sample['modules']! as String).length));
  }),
};

/// The enums of names Dart writes by hand, with the value each has for a
/// name of a newer Rust, which no name Rust sends now may read as.
final _names = <String, (List<Enum>, Enum)>{
  'RoomEventKind': (RoomEventKind.values, RoomEventKind.unknown),
};

/// What the hand-written `toJson` of each type Rust reads sends.
Map<String, List<JsonMap>> _sentByDart() {
  final narrowed = MessageSearchFilter(
    senders: const [
      RoomMemberProfile(userId: '@alice:localhost', displayName: 'Alice'),
      RoomMemberProfile(userId: '@bob:localhost', displayName: 'Bob'),
    ],
    firstDay: DateTime(2026, 3, 1, 17, 45),
    lastDay: DateTime(2026, 3, 3, 23, 59),
    kinds: MessageContentKind.values.toSet(),
  ).toJson();
  // Days are sent as the local midnights around them, the last one as the
  // midnight that ends it.
  expect(narrowed['fromMillis'], DateTime(2026, 3).millisecondsSinceEpoch);
  expect(narrowed['untilMillis'], DateTime(2026, 3, 4).millisecondsSinceEpoch);
  return {
    'AvatarChangeArgs': [
      const KeepAvatar().toJson(),
      ReplaceAvatar(Uint8List(0), contentType: 'image/png').toJson(),
      ReplaceAvatar(Uint8List(0)).toJson(),
      const RemoveAvatar().toJson(),
    ],
    'ComposerDraftTargetData': [
      const ComposerDraftTarget.reply(r'$target:localhost').toJson(),
      const ComposerDraftTarget.edit(r'$target:localhost').toJson(),
    ],
    'MessageSearchFilterData': [
      MessageSearchFilter.none.toJson(),
      // As sent where the local time is UTC, for the file to be the same
      // wherever this runs.
      {
        ...narrowed,
        'fromMillis': DateTime.utc(2026, 3).millisecondsSinceEpoch,
        'untilMillis': DateTime.utc(2026, 3, 4).millisecondsSinceEpoch,
      },
    ],
  };
}

void main() {
  final fromRust =
      jsonDecode(File(_fromRustPath).readAsStringSync()) as JsonMap;

  test('every type Rust sends samples of has a reader', () {
    expect(fromRust.keys.toSet(), {..._readers.keys, ..._names.keys});
  });

  for (final MapEntry(key: type, value: reader) in _readers.entries) {
    final samples = fromRust[type] as JsonMap? ?? const {};
    final full = (samples['full'] as List<Object?>? ?? []).cast<JsonMap>();
    final bare = (samples['bare'] as List<Object?>? ?? []).cast<JsonMap>();

    test('$type reads every key Rust sends and asks for no other', () {
      expect(full, isNotEmpty);
      // A class that is one for every variant asks each sample for the keys
      // of them all, so what it asks for is held to what any of them has.
      // Of what is inside, only the keys of the variant there show: the
      // types by hand among those have samples of their own.
      final sent = <String>{};
      final asked = <String>{};
      bool isOwn(String key) => key.lastIndexOf('.') == type.length;
      for (final sample in full) {
        final lookups = _Lookups();
        reader.read(_Noting(sample, type, lookups));
        final unread = _keysOf(
          sample,
          type,
        ).difference(lookups.found).difference(reader.passesOver);
        expect(unread, isEmpty, reason: 'unread of ${jsonEncode(sample)}');
        sent.addAll(_keysOf(sample, type));
        asked.addAll(lookups.missed.where(isOwn));
      }
      expect(asked.difference(sent), isEmpty, reason: 'Rust sends no such key');
      expect(
        reader.passesOver.difference(sent),
        isEmpty,
        reason: 'passed over, yet not sent',
      );
    });

    test('$type reads without what Rust may leave out', () {
      for (final sample in bare) {
        reader.read(sample);
      }
    });
  }

  for (final MapEntry(key: type, value: (values, unknown)) in _names.entries) {
    test('$type has every name of Rust, and no other', () {
      final samples = fromRust[type] as JsonMap? ?? const {};
      final sent = (samples['full'] as List<Object?>? ?? []).cast<String>();
      expect(sent, isNotEmpty);
      for (final name in sent) {
        expect(
          enumFromJsonOrNull(values, name),
          isNot(anyOf(isNull, unknown)),
          reason: name,
        );
      }
      final known = values.where((value) => value != unknown);
      expect(known.map((value) => value.name).toSet(), sent.toSet());
    });
  }

  test('what Dart sends is what the committed samples hold', () {
    final written =
        '${const JsonEncoder.withIndent('  ').convert(_sentByDart())}\n';
    final file = File(_fromDartPath);
    if (Platform.environment.containsKey('UPDATE_FFI_CONTRACT')) {
      file.writeAsStringSync(written);
    }
    expect(
      file.existsSync() ? file.readAsStringSync() : '',
      written,
      reason:
          'what Dart sends changed: write $_fromDartPath anew with '
          'UPDATE_FFI_CONTRACT=1 and see that the Rust tests of meteor-dto '
          'still read it',
    );
  });
}
