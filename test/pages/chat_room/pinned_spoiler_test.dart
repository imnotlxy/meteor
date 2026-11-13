import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/message_image_preview.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';
import '../../support/media_previews.dart';

const _roomId = '!pins:localhost';

Map<String, Object?> _imageMessage({required bool isSpoiler}) => {
  'id': r'$pinned',
  'content': {
    'kind': 'image',
    'image': {'source': 'mxc://test/secret'},
    if (isSpoiler) 'spoiler': <String, Object?>{},
  },
  'senderId': '@alice:test',
  'senderName': 'Alice',
  'body': 'secret.png',
  'timestampMillis': 0,
  'isMe': false,
  'isHighlighted': false,
  'canDelete': false,
  'canEdit': false,
  'canForward': false,
  'isPinned': true,
  'canPin': false,
  'canReact': false,
  'isEdited': false,
  'reactions': <Object>[],
  'readReceipts': <Object>[],
};

FakeNative _pinnedImageNative({required bool isSpoiler}) => FakeNative(
  responses: {
    ...chatRoomResponses,
    'pinned_messages': {
      'roomId': _roomId,
      'canPin': false,
      'isLoading': false,
      'messages': [
        {
          'eventId': r'$pinned',
          'message': _imageMessage(isSpoiler: isSpoiler),
          'isRedacted': false,
        },
      ],
    },
  },
);

Future<void> _openRoom(WidgetTester tester) async {
  tester.view.physicalSize = const Size(600, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final settings = createTestSettings();
  addTearDown(settings.dispose);
  await tester.pumpWidget(
    AppSettingsScope(
      controller: settings,
      child: MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: ChatRoomPage(
          roomId: _roomId,
          roomName: 'Pins',
          timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
              FakeTimeline(),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  showMediaPreviews();
  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('a pinned spoiler image stays hidden in the banner and page', (
    tester,
  ) async {
    MeteorNative.instanceForTesting = _pinnedImageNative(isSpoiler: true);
    await _openRoom(tester);
    expect(find.textContaining('Alice'), findsOneWidget);
    expect(find.byType(MessageImagePreview), findsNothing);

    await tester.tap(find.text('View all'));
    await tester.pumpAndSettle();
    expect(find.text('Alice'), findsOneWidget);
    expect(find.byType(MessageImagePreview), findsNothing);
  });

  testWidgets('a pinned plain image shows in the banner and page', (
    tester,
  ) async {
    MeteorNative.instanceForTesting = _pinnedImageNative(isSpoiler: false);
    await _openRoom(tester);
    expect(find.byType(MessageImagePreview), findsOneWidget);

    await tester.tap(find.text('View all'));
    await tester.pumpAndSettle();
    expect(find.byType(MessageImagePreview), findsOneWidget);
  });

  test('previews only offer a spoiler picture once it is revealed', () {
    final spoiler = ChatMessage.fromJson(_imageMessage(isSpoiler: true));
    expect(spoiler.previewImageSource(revealed: false), isNull);
    expect(spoiler.previewImageSource(revealed: true), 'mxc://test/secret');

    final plain = ChatMessage.fromJson(_imageMessage(isSpoiler: false));
    expect(plain.previewImageSource(revealed: false), 'mxc://test/secret');
  });
}
