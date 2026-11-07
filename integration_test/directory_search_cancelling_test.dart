import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/pages/new_chat/new_direct_chat_page.dart';
import 'package:meteor/services/native/hub.dart';

import 'support/scenario.dart';

const _searchPath = '/user_directory/search';

void main() {
  scenario('a changed search ends the one the server has not answered yet', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    await me.createRoom('Rocket lab');
    final requests = scenario.homeserver.requests;
    requests.hold(
      (request) =>
          request.path.endsWith(_searchPath) &&
          requests.fromApp(pathEnding: _searchPath).length == 1,
    );

    final app = await scenario.launchApp(signedInAs: me);
    await app.waitFor(find.text('Rocket lab'));
    final navigator = Navigator.of(
      find.text('Rocket lab').evaluate().first,
      rootNavigator: true,
    );

    Object? endOfFirstSearch;
    Future<List<DirectChatUserEntry>> search(
      String query, {
      CommandCancellation? cancellation,
    }) {
      final answer = Hub.searchDirectChatUsers(
        query,
        cancellation: cancellation,
      );
      if (query == 'fri') {
        answer.then<void>(
          (users) => endOfFirstSearch = users,
          onError: (Object error) => endOfFirstSearch = error,
        );
      }
      return answer;
    }

    final closed = navigator.push(
      MaterialPageRoute<void>(
        builder: (_) => NewDirectChatPage(searchUsers: search),
      ),
    );
    final searchBar = find.descendant(
      of: find.byType(NewDirectChatPage),
      matching: find.byType(TextField),
    );
    await app.waitFor(searchBar);

    await app.enterText(searchBar, 'fri');
    await app.waitUntil(
      'the first search to reach the server',
      () => requests.fromApp(pathEnding: _searchPath).isNotEmpty,
    );
    await app.enterText(searchBar, friend.userId);

    await app.waitUntil(
      'the first search to end',
      () => endOfFirstSearch != null,
    );
    expect(
      endOfFirstSearch,
      isA<HubException>().having(
        (error) => error.code,
        'code',
        HubErrorCode.cancelled,
      ),
    );
    expect(requests.fromApp(pathEnding: _searchPath).first.status, isNull);

    await app.waitFor(find.widgetWithText(ListTile, friend.userId));
    navigator.pop();
    await closed;
  });
}
