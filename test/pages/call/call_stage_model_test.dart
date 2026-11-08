import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/pages/call/call_stage_model.dart';
import 'package:meteor/pages/call/call_tile.dart';
import 'package:meteor/services/call/call_media_controller.dart';

import 'call_fakes.dart';

const _carol = '@carol:x';
const _dave = '@dave:x';

CallMediaParticipant _video(String userId) =>
    peerMedia(userId: userId).withVideo();

CallMediaParticipant _unknown(String identity) => CallMediaParticipant(
  member: null,
  identity: identity,
  unverifiedDevice: false,
  audioPublished: true,
);

void main() {
  group('callStageOf', () {
    test('one other device without video is a voice call', () {
      final stage = callStageOf(participants: [peerMedia()], selfVideo: false);
      expect(stage.layout, CallLayout.voice);
      expect(stage.tiles, [CallTileId.of(peerMedia())]);
    });

    test('nobody else yet is a voice call', () {
      final stage = callStageOf(participants: const [], selfVideo: false);
      expect(stage.layout, CallLayout.voice);
      expect(stage.tiles, isEmpty);
    });

    test('the own camera alone with one other faces them, floating', () {
      final stage = callStageOf(participants: [peerMedia()], selfVideo: true);
      expect(stage.layout, CallLayout.spotlight);
      expect(stage.spotlight, CallTileId.of(peerMedia()));
      expect(stage.tiles, isEmpty);
      expect(stage.floatingSelf, isTrue);
      expect(stage.pinned, isFalse);
    });

    test('the other one sending video faces them, without a self view', () {
      final stage = callStageOf(participants: [_video(bob)], selfVideo: false);
      expect(stage.layout, CallLayout.spotlight);
      expect(stage.floatingSelf, isFalse);
    });

    test('more than one other device is a grid, even without video', () {
      final stage = callStageOf(
        participants: [
          peerMedia(),
          peerMedia(userId: _carol),
        ],
        selfVideo: false,
      );
      expect(stage.layout, CallLayout.grid);
      expect(stage.tiles, [
        CallTileId.of(peerMedia()),
        CallTileId.of(peerMedia(userId: _carol)),
      ]);
    });

    test('the own camera takes the last tile of a grid', () {
      final stage = callStageOf(
        participants: [
          peerMedia(),
          peerMedia(userId: _carol),
        ],
        selfVideo: true,
      );
      expect(stage.tiles.last, CallTileId.self);
      expect(stage.tiles, hasLength(3));
    });

    test('a pinned tile takes the spotlight, the others the strip', () {
      final carol = CallTileId.of(peerMedia(userId: _carol));
      final stage = callStageOf(
        participants: [
          peerMedia(),
          peerMedia(userId: _carol),
          peerMedia(userId: _dave),
        ],
        selfVideo: true,
        pinned: carol,
      );
      expect(stage.layout, CallLayout.spotlight);
      expect(stage.spotlight, carol);
      expect(stage.pinned, isTrue);
      expect(stage.tiles, [
        CallTileId.of(peerMedia()),
        CallTileId.of(peerMedia(userId: _dave)),
        CallTileId.self,
      ]);
    });

    test('a pinned device that left gives the grid back', () {
      final stage = callStageOf(
        participants: [
          peerMedia(),
          peerMedia(userId: _carol),
        ],
        selfVideo: false,
        pinned: CallTileId.of(peerMedia(userId: _dave)),
      );
      expect(stage.layout, CallLayout.grid);
    });

    test('the own camera can be pinned over the one other', () {
      final stage = callStageOf(
        participants: [peerMedia()],
        selfVideo: true,
        pinned: CallTileId.self,
      );
      expect(stage.spotlight, CallTileId.self);
      expect(stage.tiles, [CallTileId.of(peerMedia())]);
      expect(stage.floatingSelf, isFalse);
    });

    test('pinning the only tile changes nothing', () {
      final bobTile = CallTileId.of(peerMedia());
      final stage = callStageOf(
        participants: [_video(bob)],
        selfVideo: false,
        pinned: bobTile,
      );
      expect(stage.pinned, isFalse);
    });
  });

  group('CallTileId', () {
    test('media no member claims never takes a member tile', () {
      // Even under the very string a member's membership goes by.
      final unknown = CallTileId.of(_unknown('$bob-member'));
      expect(unknown, isNot(CallTileId.of(peerMedia())));
      expect(unknown.matches(peerMedia()), isFalse);
      expect(unknown.matches(_unknown('$bob-member')), isTrue);
      expect(CallTileId.self.matches(peerMedia()), isFalse);
    });

    test('memberships of two users under the same id stay apart', () {
      CallMediaParticipant claiming(String userId) => CallMediaParticipant(
        member: CallParticipant(
          userId: userId,
          deviceId: 'DEVICE',
          memberId: 'same',
          intent: CallIntent.audio,
          livekitIdentities: ['$userId-identity'],
          isOwnDevice: false,
          joinedAt: DateTime(2026, 11, 8, 12),
        ),
        identity: '$userId-identity',
        unverifiedDevice: false,
        audioPublished: true,
      );
      final bobs = claiming(bob);
      final carols = claiming(_carol);
      final carol = CallTileId.of(carols);
      expect(carol, isNot(CallTileId.of(bobs)));
      expect(carol.matches(bobs), isFalse);

      final state = mediaState(participants: [bobs, carols]);
      expect(callTileViewOf(state, carol)!.userId, _carol);
      final stage = callStageOf(
        participants: [bobs, carols],
        selfVideo: false,
        pinned: carol,
      );
      expect(stage.spotlight, carol);
      expect(stage.tiles, [CallTileId.of(bobs)]);
    });
  });

  group('callTileViewOf', () {
    CallMediaState state(List<CallMediaParticipant> participants) =>
        mediaState(participants: participants);

    test('names unknown media by nobody', () {
      final media = _unknown('stranger');
      final view = callTileViewOf(state([media]), CallTileId.of(media))!;
      expect(view.userId, isNull);
      expect(view.unknown, isTrue);
    });

    test('tells a member by their user', () {
      final view = callTileViewOf(
        state([peerMedia()]),
        CallTileId.of(peerMedia()),
      )!;
      expect(view.userId, bob);
      expect(view.unknown, isFalse);
    });

    test('a member without media yet is not muted, just waiting', () {
      final waiting = CallMediaParticipant(
        member: participant(bob),
        identity: null,
        unverifiedDevice: false,
      );
      final view = callTileViewOf(state([waiting]), CallTileId.of(waiting))!;
      expect(view.hasMedia, isFalse);
      expect(view.muted, isFalse);
    });

    test('carries what the tile tells of', () {
      final view = callTileViewOf(
        state([
          peerMedia(
            audioMuted: true,
            unverified: true,
            undecryptable: true,
            speaking: true,
          ),
        ]),
        CallTileId.of(peerMedia()),
      )!;
      expect(view.muted, isTrue);
      expect(view.unverified, isTrue);
      expect(view.undecryptable, isTrue);
      expect(view.speaking, isTrue);
    });

    test('is gone once its device left', () {
      expect(callTileViewOf(state([]), CallTileId.of(peerMedia())), isNull);
    });

    test('the own tile follows the microphone', () {
      expect(
        callTileViewOf(
          mediaState(microphoneWanted: false),
          CallTileId.self,
        )!.muted,
        isTrue,
      );
      expect(callTileViewOf(mediaState(), CallTileId.self)!.muted, isFalse);
    });
  });

  group('callGridOf', () {
    test('one tile fills the space', () {
      final grid = callGridOf(1, const Size(800, 450), spacing: 0);
      expect(grid.columns, 1);
      expect(grid.tileSize, const Size(800, 450));
    });

    test('four in a wide space make two by two', () {
      final grid = callGridOf(4, const Size(1600, 900), spacing: 0);
      expect((grid.columns, grid.rows), (2, 2));
    });

    test('six in a wide space make three by two', () {
      final grid = callGridOf(6, const Size(1600, 800), spacing: 0);
      expect((grid.columns, grid.rows), (3, 2));
    });

    test('three on a phone stack', () {
      final grid = callGridOf(3, const Size(400, 700), spacing: 0);
      expect((grid.columns, grid.rows), (1, 3));
      expect(grid.scrolls(const Size(400, 700)), isFalse);
    });

    test('too many for the space scroll at the smallest size', () {
      const area = Size(400, 600);
      final grid = callGridOf(30, area, spacing: 8, minTileWidth: 160);
      expect(grid.columns, 2);
      expect(grid.rows, 15);
      expect(grid.tileSize.width, greaterThanOrEqualTo(160));
      expect(grid.scrolls(area), isTrue);
    });

    test('tiles that fit never scroll', () {
      for (var count = 1; count <= 9; count++) {
        const area = Size(1280, 600);
        final grid = callGridOf(count, area);
        expect(grid.scrolls(area), isFalse, reason: '$count tiles');
        expect(grid.columns * grid.rows, greaterThanOrEqualTo(count));
      }
    });
  });
}

extension on CallMediaParticipant {
  CallMediaParticipant withVideo() => CallMediaParticipant(
    member: member,
    identity: identity,
    unverifiedDevice: unverifiedDevice,
    audioPublished: audioPublished,
    audioMuted: audioMuted,
    videoPublished: true,
    speaking: speaking,
    undecryptable: undecryptable,
  );
}
