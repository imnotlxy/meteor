import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/logging_proxy.dart';
import 'support/scenario.dart';

const _response = 'org.matrix.msc3381.poll.response';

/// The answer [text] of a poll, shown as chosen.
Finder _chosen(String text) => find.byWidgetPredicate(
  (widget) =>
      widget is Semantics &&
      widget.properties.checked == true &&
      (widget.properties.label ?? '').startsWith(text),
);

void main() {
  scenario('choices of a multiple choice poll add up before the server '
      'answers', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Fruit stand', invite: [me]);
    await me.join(room);
    final poll = await friend.sendEvent(room, 'org.matrix.msc3381.poll.start', {
      'org.matrix.msc1767.text': 'Which fruits?',
      'org.matrix.msc3381.poll.start': {
        'question': {'org.matrix.msc1767.text': 'Which fruits?'},
        'kind': 'org.matrix.msc3381.poll.disclosed',
        'max_selections': 3,
        'answers': [
          {'id': 'apple', 'org.matrix.msc1767.text': 'Apple'},
          {'id': 'banana', 'org.matrix.msc1767.text': 'Banana'},
          {'id': 'cherry', 'org.matrix.msc1767.text': 'Cherry'},
        ],
      },
    });
    final requests = scenario.homeserver.requests;
    final votes = requests.hold(
      (request) => request.method == 'PUT' && request.path.contains(_response),
    );

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Fruit stand'));
    await app.waitFor(find.text('Which fruits?'));

    await app.tap(find.text('Apple'));
    await app.waitFor(_chosen('Apple'));
    await app.tap(find.text('Banana'));
    await app.waitFor(_chosen('Banana'));
    expect(_chosen('Apple'), findsOneWidget);
    await app.tap(find.text('Apple'));
    await app.waitUntil(
      'Apple to be taken back while no vote reached the server',
      () => _chosen('Apple').evaluate().isEmpty,
    );
    expect(_chosen('Banana'), findsOneWidget);
    await app.shot('choices-before-the-server-answers');

    votes.release();
    List<RecordedRequest> sentVotes() => requests
        .fromApp(method: 'PUT')
        .where((request) => request.path.contains(_response))
        .toList();
    await app.waitUntil(
      'the server to take every vote',
      () =>
          sentVotes().length == 3 &&
          sentVotes().every((request) => request.status == HttpStatus.ok),
    );
    expect(sentVotes().map((request) => _answersOf(request.jsonBody)), [
      ['apple'],
      ['apple', 'banana'],
      ['banana'],
    ]);
    final latest = await me.waitForEvent(
      room,
      (event) => event['type'] == _response && event['sender'] == me.userId,
    );
    expect(_answersOf(latest['content'] as Map<String, Object?>?), ['banana']);
    expect(
      (latest['content'] as Map<String, Object?>)['m.relates_to'],
      containsPair('event_id', poll),
    );
  });
}

List<Object?> _answersOf(Map<String, Object?>? content) =>
    ((content?[_response] as Map<String, Object?>?)?['answers']
        as List<Object?>?) ??
    const [];
