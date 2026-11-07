import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/new_chat/new_direct_chat_page.dart';
import 'package:meteor/widgets/directory_search_error.dart';

import 'support/scenario.dart';

const _searchPath = '/user_directory/search';

void main() {
  scenario('a failing search shows its error and retries when asked', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    await me.createRoom('Rocket lab');
    var serverFails = true;
    scenario.homeserver.failWhile(_searchPath, () => serverFails);

    final app = await scenario.launchApp(signedInAs: me);
    await app.waitFor(find.text('Rocket lab'));
    final navigator = Navigator.of(
      find.text('Rocket lab').evaluate().first,
      rootNavigator: true,
    );
    final closed = navigator.push(
      MaterialPageRoute<void>(builder: (_) => NewDirectChatPage()),
    );
    final searchBar = find.descendant(
      of: find.byType(NewDirectChatPage),
      matching: find.byType(TextField),
    );
    await app.waitFor(searchBar);

    await app.enterText(searchBar, 'friend');
    await app.waitFor(find.byType(DirectorySearchError));

    serverFails = false;
    await app.tap(find.text('Retry'));

    await app.waitFor(find.text('No users found.'));
    expect(find.byType(DirectorySearchError), findsNothing);
    navigator.pop();
    await closed;
  });
}
