import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/interrupted_room_folder_save.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/room_folder_editor_page.dart';
import 'package:meteor/services/native/hub.dart';

const _rooms = [
  RoomSummary(id: '!a', name: 'Alpha', folders: ['Work']),
  RoomSummary(id: '!b', name: 'Beta', folders: ['Work']),
  RoomSummary(id: '!c', name: 'Gamma'),
];

Future<void> _pumpEditor(
  WidgetTester tester, {
  String? folderName = 'Work',
  List<String> folderNames = const ['Work'],
  InterruptedRoomFolderSave? interrupted,
  required RoomFolderSaver onSave,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RoomFolderEditorPage(
        folderName: folderName,
        rooms: _rooms,
        folderNames: folderNames,
        interrupted: interrupted,
        onSave: onSave,
        onDelete: () {},
      ),
    ),
  );
  await tester.pump();
}

Finder get _saveButton => find.byType(FilledButton);

bool _canSave(WidgetTester tester) =>
    tester.widget<FilledButton>(_saveButton).onPressed != null;

void main() {
  testWidgets('saves only what the user changed', (tester) async {
    RoomFolderSave? saved;
    await _pumpEditor(
      tester,
      onSave: (save, _) async {
        saved = save;
        return null;
      },
    );

    await tester.tap(find.text('Alpha'));
    await tester.tap(find.text('Gamma'));
    await tester.pump();
    await tester.tap(_saveButton);
    await tester.pump();

    expect(saved?.name, 'Work');
    expect(saved?.addedRoomIds, {'!c'});
    expect(saved?.removedRoomIds, {'!a'});
  });

  testWidgets('a name taken meanwhile keeps the edits and asks for another', (
    tester,
  ) async {
    await _pumpEditor(
      tester,
      onSave: (_, _) async => const HubException(
        'Another folder is named Job',
        code: HubErrorCode.folderExists,
      ),
    );

    await tester.enterText(find.byType(TextField).first, 'Job');
    await tester.tap(find.text('Gamma'));
    await tester.pump();
    await tester.tap(_saveButton);
    await tester.pump();

    expect(find.text('A folder with this name already exists'), findsOneWidget);
    expect(_canSave(tester), isFalse);
    expect(
      tester.widget<CheckboxListTile>(find.byKey(const ValueKey('!c'))).value,
      isTrue,
    );

    await tester.enterText(find.byType(TextField).first, 'Gig');
    await tester.pump();

    expect(_canSave(tester), isTrue);
  });

  testWidgets('a failed save stays open to try again', (tester) async {
    var attempts = 0;
    await _pumpEditor(
      tester,
      onSave: (_, _) async {
        attempts++;
        return const HubException('down', code: HubErrorCode.network);
      },
    );

    await tester.tap(find.text('Gamma'));
    await tester.pump();
    await tester.tap(_saveButton);
    await tester.pump();

    expect(find.textContaining('Failed to update folders'), findsOneWidget);
    expect(_canSave(tester), isTrue);

    await tester.tap(_saveButton);
    await tester.pump();

    expect(attempts, 2);
  });

  testWidgets('a save cut short by the end of the session shows no failure', (
    tester,
  ) async {
    await _pumpEditor(
      tester,
      onSave: (_, _) async =>
          const HubException('Not logged in', code: HubErrorCode.sessionEnded),
    );

    await tester.tap(find.text('Gamma'));
    await tester.pump();
    await tester.tap(_saveButton);
    await tester.pump();

    expect(find.textContaining('Failed to update folders'), findsNothing);
    expect(find.textContaining('signed out'), findsNothing);
  });

  testWidgets('cannot be saved twice while saving', (tester) async {
    final finished = Completer<HubException?>();
    await _pumpEditor(tester, onSave: (_, _) => finished.future);

    await tester.tap(find.text('Gamma'));
    await tester.pump();
    await tester.tap(_saveButton);
    await tester.pump();

    expect(_canSave(tester), isFalse);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);

    finished.complete(const HubException('down'));
    await tester.pump();
  });

  testWidgets('leaving while saving gives the save up', (tester) async {
    final finished = Completer<HubException?>();
    CommandCancellation? saving;
    await _pumpEditor(
      tester,
      onSave: (_, cancellation) {
        saving = cancellation;
        return finished.future;
      },
    );

    await tester.tap(find.text('Gamma'));
    await tester.pump();
    await tester.tap(_saveButton);
    await tester.pump();
    expect(saving?.isCancelled, isFalse);

    await tester.pumpWidget(const SizedBox());

    expect(saving?.isCancelled, isTrue);
    finished.complete(const HubException('cancelled'));
    await tester.pump();
  });

  testWidgets('carries on with an interrupted rename', (tester) async {
    RoomFolderSave? saved;
    await _pumpEditor(
      tester,
      folderNames: const ['Work', 'Job'],
      interrupted: const InterruptedRoomFolderSave(
        name: 'Job',
        addedRoomIds: ['!c'],
        removedRoomIds: ['!b'],
      ),
      onSave: (save, _) async {
        saved = save;
        return null;
      },
    );

    expect(find.text('A folder with this name already exists'), findsNothing);

    await tester.tap(_saveButton);
    await tester.pump();

    expect(saved?.name, 'Job');
    expect(saved?.addedRoomIds, {'!c'});
    expect(saved?.removedRoomIds, {'!b'});
  });
}
