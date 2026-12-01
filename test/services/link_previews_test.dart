import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/link_preview.dart';
import 'package:meteor/services/link_previews.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/account_scope.dart';

const _roomId = '!links:localhost';
const _page = 'https://example.org/rocket';
const _rocket = LinkPreview(url: _page, title: 'Rocket launch');
final _start = DateTime(2026, 11, 14, 10);

void main() {
  LinkPreviews previews() => AccountScope.forTesting.part(LinkPreviews.of);
  late List<Completer<LinkPreviewAnswer>> asked;
  late DateTime now;

  Future<LinkPreview?> request() =>
      previews().request(_roomId, _page, inEncryptedRooms: false);

  LinkPreviewAnswer holdingFor(LinkPreview? preview, Duration span) =>
      LinkPreviewAnswer(preview: preview, freshUntil: now.add(span));

  setUp(() {
    asked = [];
    now = _start;
    AccountScope.endForTesting();
    previews()
      ..clock = (() => now)
      ..fetcher = (roomId, url, {required inEncryptedRooms}) {
        final answer = Completer<LinkPreviewAnswer>();
        asked.add(answer);
        return answer.future;
      };
  });

  tearDown(AccountScope.endForTesting);

  test(
    'a page asked about by several messages at once is asked once',
    () async {
      final first = request();
      final second = request();
      asked.single.complete(holdingFor(_rocket, const Duration(hours: 24)));

      expect(await first, same(_rocket));
      expect(await second, same(_rocket));
      expect(previews().answered(_page), same(_rocket));
      expect(await request(), same(_rocket));
      expect(asked, hasLength(1));
    },
  );

  test('a page without a preview is answered too', () async {
    final answer = request();
    asked.single.complete(holdingFor(null, const Duration(hours: 1)));

    expect(await answer, isNull);
    expect(previews().isAnswered(_page), isTrue);
    expect(previews().isFresh(_page), isTrue);
  });

  test('an answer is asked for again once it no longer holds', () async {
    final first = request();
    asked.single.complete(holdingFor(null, const Duration(hours: 1)));
    await first;

    now = now.add(const Duration(minutes: 59));
    expect(previews().isFresh(_page), isTrue);
    expect(await request(), isNull);
    expect(asked, hasLength(1));

    now = now.add(const Duration(minutes: 2));
    expect(previews().isFresh(_page), isFalse);
    expect(previews().isAnswered(_page), isTrue);
    final again = request();
    asked.last.complete(holdingFor(_rocket, const Duration(hours: 24)));

    expect(await again, same(_rocket));
    expect(asked, hasLength(2));
    expect(previews().isFresh(_page), isTrue);
  });

  test('an answer that is not to be kept is not', () async {
    final answer = request();
    asked.single.complete(const LinkPreviewAnswer());

    expect(await answer, isNull);
    expect(previews().isAnswered(_page), isFalse);
    unawaited(request());
    expect(asked, hasLength(2));
  });

  test('an answer that stopped holding goes when the next is not to be '
      'kept', () async {
    final first = request();
    asked.single.complete(holdingFor(_rocket, const Duration(hours: 1)));
    await first;

    now = now.add(const Duration(hours: 2));
    final again = request();
    asked.last.complete(const LinkPreviewAnswer());

    expect(await again, isNull);
    expect(previews().isAnswered(_page), isFalse);
    expect(previews().answered(_page), isNull);
  });

  test('a homeserver that could not be reached is asked again', () async {
    final failed = request();
    asked.single.completeError(
      const HubException('offline', code: HubErrorCode.network),
    );

    expect(await failed, isNull);
    expect(previews().isAnswered(_page), isFalse);
    unawaited(request());
    expect(asked, hasLength(2));
  });

  test('an answer for the account switched away from is not kept', () async {
    final answer = request();
    AccountScope.endForTesting();
    asked.single.complete(holdingFor(_rocket, const Duration(hours: 24)));
    await answer;

    expect(previews().isAnswered(_page), isFalse);
  });
}
