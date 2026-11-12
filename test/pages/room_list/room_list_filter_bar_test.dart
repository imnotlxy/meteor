import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/room_list/room_folders.dart';
import 'package:meteor/pages/room_list/room_list_filter.dart';

const _folders = [RoomFolder(name: 'Work'), RoomFolder(name: 'Zebra')];

class _Selection {
  final Set<RoomListFilter> filters;
  final String? folder;

  const _Selection({this.filters = const {}, this.folder});
}

Widget _harness(
  ValueNotifier<_Selection> selection, {
  required double width,
  bool disableAnimations = false,
}) {
  return MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    locale: const Locale('en'),
    home: Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(disableAnimations: disableAnimations),
        child: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              child: ValueListenableBuilder(
                valueListenable: selection,
                builder: (context, shown, _) => RoomListFilterBar(
                  selected: shown.filters,
                  counts: const {RoomListFilter.unread: 3},
                  onToggled: (filter) => selection.value = _Selection(
                    filters: RoomListFilter.toggle(shown.filters, filter),
                    folder: shown.folder,
                  ),
                  folders: _folders,
                  selectedFolder: shown.folder,
                  onFolderSelected: (folder) => selection.value = _Selection(
                    filters: shown.filters,
                    folder: folder,
                  ),
                  onEditFolder: (_) {},
                  onDeleteFolder: (_) {},
                  onNewFolder: () {},
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

const _narrow = 320.0;

ScrollPosition _position(WidgetTester tester) =>
    tester.state<ScrollableState>(find.byType(Scrollable)).position;

void _expectInView(WidgetTester tester, Finder chip) {
  final rect = tester.getRect(chip);
  expect(rect.left, greaterThanOrEqualTo(0));
  expect(rect.right, lessThanOrEqualTo(_narrow));
}

void main() {
  final zebra = find.byKey(const ValueKey(('folder', 'Zebra')));
  final invites = find.byKey(const ValueKey(RoomListFilter.invites));
  final unread = find.byKey(const ValueKey(RoomListFilter.unread));

  testWidgets('a wide list shows the whole row as it is', (tester) async {
    final selection = ValueNotifier(const _Selection());
    addTearDown(selection.dispose);
    tester.view.physicalSize = const Size(1600, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_harness(selection, width: 1600));
    await tester.pump();

    expect(_position(tester).maxScrollExtent, 0);
    expect(find.byType(ShaderMask), findsNothing);
    expect(tester.getTopLeft(unread).dx, 16);

    selection.value = const _Selection(folder: 'Zebra');
    await tester.pumpAndSettle();
    expect(_position(tester).pixels, 0);
    expect(tester.getTopLeft(unread).dx, 16);
  });

  testWidgets('a chip selected out of view scrolls into it', (tester) async {
    final selection = ValueNotifier(const _Selection());
    addTearDown(selection.dispose);
    await tester.pumpWidget(_harness(selection, width: _narrow));
    await tester.pump();
    expect(tester.getRect(zebra).left, greaterThan(_narrow));

    selection.value = const _Selection(folder: 'Zebra');
    await tester.pump();
    expect(_position(tester).pixels, 0, reason: 'animates there');
    await tester.pumpAndSettle();
    _expectInView(tester, zebra);

    selection.value = const _Selection(
      filters: {RoomListFilter.unread},
      folder: 'Zebra',
    );
    await tester.pumpAndSettle();
    _expectInView(tester, unread);
    expect(_position(tester).pixels, 0);

    selection.value = const _Selection(
      filters: {RoomListFilter.unread, RoomListFilter.invites},
      folder: 'Zebra',
    );
    await tester.pumpAndSettle();
    _expectInView(tester, invites);
  });

  testWidgets('letting go of a chip leaves the row where it is', (
    tester,
  ) async {
    final selection = ValueNotifier(
      const _Selection(filters: {RoomListFilter.unread}),
    );
    addTearDown(selection.dispose);
    await tester.pumpWidget(_harness(selection, width: _narrow));
    await tester.pump();
    _position(tester).jumpTo(_position(tester).maxScrollExtent);
    await tester.pump();

    selection.value = const _Selection();
    await tester.pumpAndSettle();
    expect(_position(tester).pixels, _position(tester).maxScrollExtent);
  });

  testWidgets('a bar that comes up with a selection starts at it', (
    tester,
  ) async {
    final selection = ValueNotifier(const _Selection(folder: 'Zebra'));
    addTearDown(selection.dispose);
    await tester.pumpWidget(_harness(selection, width: _narrow));
    await tester.pump();

    expect(tester.hasRunningAnimations, isFalse);
    _expectInView(tester, zebra);
  });

  testWidgets('with reduced motion the selected chip is there at once', (
    tester,
  ) async {
    final selection = ValueNotifier(const _Selection());
    addTearDown(selection.dispose);
    await tester.pumpWidget(
      _harness(selection, width: _narrow, disableAnimations: true),
    );
    await tester.pump();

    selection.value = const _Selection(folder: 'Zebra');
    await tester.pump();
    expect(_position(tester).pixels, greaterThan(0));
    await tester.pump();
    _expectInView(tester, zebra);
  });
}
