import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/shared_content.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/share_extension/main.dart';
import 'package:meteor/share_extension/share_host.dart';
import 'package:meteor/share_extension/share_sheet.dart';

import '../support/fake_native.dart';

Map<String, Object?> _room(String name, {required int lastMessageAt}) => {
  'id': '!${name.toLowerCase()}:localhost',
  'name': name,
  'isInvited': false,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'joinedMembersCount': 3,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'showsMediaPreviews': true,
  'canSendMessages': true,
  'aliases': <String>[],
  'folders': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
  'lastMessage': {
    'preview': {'type': 'text', 'body': 'hi'},
    'timestampMillis': lastMessageAt,
    'senderId': '@bob:localhost',
    'senderName': 'Bob',
    'isOwnMessage': false,
    'isSystem': false,
    'isMention': false,
    'isReplacement': false,
  },
};

Map<String, Object?> _account(
  String id, {
  bool isActive = false,
  bool needsSignIn = false,
}) => {
  'id': id,
  'userId': '@$id:localhost',
  'homeserverUrl': 'https://localhost',
  'isActive': isActive,
  'needsSignIn': needsSignIn,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
};

NativeCommandResult _failure(HubErrorCode code) => NativeCommandResult(
  ok: false,
  error: code.name,
  json: null,
  bytes: null,
  errorCode: code.name,
);

const _photo = SharedFile(
  path: '/nowhere/photo.jpg',
  name: 'photo.jpg',
  mimeType: 'image/jpeg',
  size: 3,
  width: 40,
  height: 30,
);

const _second = SharedFile(
  path: '/nowhere/second.png',
  name: 'second.png',
  mimeType: 'image/png',
  size: 3,
);

/// What the sheet says became of each message, by its label.
Map<String, String?> outcomes(WidgetTester tester) => {
  for (final row in tester.widgetList<Row>(
    find.ancestor(
      of: find.byWidgetPredicate(
        (widget) => widget is Icon && widget.semanticLabel != null,
      ),
      matching: find.byType(Row),
    ),
  ))
    ((row.children.last as Expanded).child as Text).data!:
        (row.children.first as Icon).semanticLabel,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late FakeNative native;
  late List<String> hostCalls;

  setUp(() {
    hostCalls = [];
    messenger.setMockMethodCallHandler(ShareHost.channel, (call) async {
      hostCalls.add(call.method);
      return null;
    });
    Map<String, Object?> chats(Map<String, Object?> args) => {
      'state': 'stored',
      'rooms': args['accountId'] == 'a'
          ? [
              _room('Older', lastMessageAt: 100),
              _room('Newest', lastMessageAt: 300),
            ]
          : [_room('Elsewhere', lastMessageAt: 100)],
    };
    native = FakeNative(
      responses: {
        'share_accounts': {
          'accounts': [_account('a', isActive: true), _account('b')],
        },
        'share_rooms': chats,
        'share_refresh_rooms': chats,
      },
    );
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(ShareHost.channel, null);
    MeteorNative.instanceForTesting = null;
  });

  /// The sheet keeps showing its progress once it is through, as the host
  /// closes it, so nothing ever settles.
  Future<void> finish(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
  }

  Future<void> open(
    WidgetTester tester,
    SharedContent content, {
    bool settles = true,
  }) async {
    tester.view.physicalSize = const Size(420, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: ShareSheet(
          hub: const ShareHub('/data'),
          host: const ShareHost(),
          content: content,
        ),
      ),
    );
    await (settles ? tester.pumpAndSettle() : finish(tester));
  }

  FilledButton sendButton(WidgetTester tester) =>
      tester.widget(find.widgetWithText(FilledButton, 'Send'));

  testWidgets('lists the chats of the account in front, the latest first', (
    tester,
  ) async {
    await open(tester, const SharedContent(id: 's', text: 'hello'));

    expect(native.argsOf('share_rooms').single, {
      'dataDir': '/data',
      'accountId': 'a',
    });
    expect(
      tester.getTopLeft(find.text('Newest')).dy,
      lessThan(tester.getTopLeft(find.text('Older')).dy),
    );
    expect(sendButton(tester).onPressed, isNull);
  });

  testWidgets('sends the text as edited to the chat picked and closes', (
    tester,
  ) async {
    await open(tester, const SharedContent(id: 's', text: 'hello'));

    await tester.enterText(find.widgetWithText(TextField, 'hello'), ' hi ');
    await tester.tap(find.text('Newest'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Send'));
    await finish(tester);

    expect(native.argsOf('share_send').single, {
      'dataDir': '/data',
      'shareId': 's',
      'accountId': 'a',
      'roomId': '!newest:localhost',
      'text': 'hi',
      'files': <Object?>[],
    });
    expect(native.commandNames.last, 'share_close');
    expect(hostCalls, ['done']);
  });

  testWidgets('sends a picture with what the runner read of it', (
    tester,
  ) async {
    final moving = SharedFile.fromMap(const {
      'path': '/nowhere/moving.gif',
      'name': 'moving.gif',
      'mimeType': 'image/gif',
      'size': 3,
      'width': 40,
      'height': 30,
      'isAnimated': true,
      'thumbnail': {
        'path': '/nowhere/thumbnail',
        'mimeType': 'image/jpeg',
        'width': 40,
        'height': 30,
      },
    });
    await open(tester, SharedContent(id: 's', files: [moving]));

    expect(find.text('Add a caption'), findsOneWidget);
    await tester.tap(find.text('Older'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Send'));
    await finish(tester);

    final args = native.argsOf('share_send').single;
    expect(args.containsKey('text'), isFalse);
    expect(args['files'], [
      {
        'path': '/nowhere/moving.gif',
        'fileName': 'moving.gif',
        'mimeType': 'image/gif',
        'width': 40,
        'height': 30,
        'isAnimated': true,
        'thumbnail': {
          'path': '/nowhere/thumbnail',
          'mimeType': 'image/jpeg',
          'width': 40,
          'height': 30,
        },
      },
    ]);
  });

  testWidgets('shows the small copy of a picture and sends the picture', (
    tester,
  ) async {
    final photo = SharedFile.fromMap(const {
      'path': '/nowhere/photo.jpg',
      'name': 'photo.jpg',
      'mimeType': 'image/jpeg',
      'size': 3,
      'previewPath': '/nowhere/preview',
    });
    await open(tester, SharedContent(id: 's', files: [photo]));

    final shown = tester.widget<Image>(find.byType(Image)).image as ResizeImage;
    expect((shown.imageProvider as FileImage).file.path, '/nowhere/preview');
    await tester.tap(find.text('Older'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Send'));
    await finish(tester);
    final files = native.argsOf('share_send').single['files']! as List<Object?>;
    expect(
      (files.single! as Map<Object?, Object?>)['path'],
      '/nowhere/photo.jpg',
    );
  });

  testWidgets('draws no picture the platform made no small copy of', (
    tester,
  ) async {
    final scan = SharedFile.fromMap(const {
      'path': '/nowhere/scan.tiff',
      'name': 'scan.tiff',
      'mimeType': 'image/tiff',
      'size': 3,
    });
    await open(tester, SharedContent(id: 's', files: [scan]));

    expect(find.byType(Image), findsNothing);
    expect(find.byIcon(Icons.image_outlined), findsOneWidget);
  });

  testWidgets('shows the chats of the other account once it is picked', (
    tester,
  ) async {
    await open(tester, const SharedContent(id: 's', text: 'hello'));

    await tester.tap(find.text('Newest'));
    await tester.pump();
    await tester.tap(find.text('@b:localhost'));
    await tester.pumpAndSettle();

    expect(find.text('Newest'), findsNothing);
    expect(sendButton(tester).onPressed, isNull);
    await tester.tap(find.text('Elsewhere'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Send'));
    await finish(tester);
    expect(native.argsOf('share_send').single['accountId'], 'b');
  });

  testWidgets('drops the chats of an account that answers after the switch', (
    tester,
  ) async {
    final chatsOfA = Completer<void>();
    native.responses['share_refresh_rooms'] = native.responses['share_rooms'] =
        (Map<String, Object?> args) async {
          if (args['accountId'] == 'a') {
            await chatsOfA.future;
            return {
              'state': 'stored',
              'rooms': [_room('Late', lastMessageAt: 100)],
            };
          }
          return {
            'state': 'stored',
            'rooms': [_room('Elsewhere', lastMessageAt: 100)],
          };
        };
    await open(
      tester,
      const SharedContent(id: 's', text: 'hello'),
      settles: false,
    );

    await tester.tap(find.text('@b:localhost'));
    await tester.pumpAndSettle();
    chatsOfA.complete();
    await tester.pumpAndSettle();

    expect(find.text('Elsewhere'), findsOneWidget);
    expect(find.text('Late'), findsNothing);
  });

  testWidgets('moves nothing while it waits for the accounts and the chats', (
    tester,
  ) async {
    final accounts = Completer<void>();
    final chats = Completer<void>();
    native.responses['share_accounts'] = (Map<String, Object?> args) async {
      await accounts.future;
      return {
        'accounts': [_account('a', isActive: true)],
      };
    };
    native.responses['share_refresh_rooms'] = native.responses['share_rooms'] =
        (Map<String, Object?> args) async {
          await chats.future;
          return {
            'state': 'stored',
            'rooms': [_room('Late', lastMessageAt: 100)],
          };
        };
    await open(
      tester,
      const SharedContent(id: 's', text: 'hello'),
      settles: false,
    );

    expect(find.text('Getting ready…'), findsOneWidget);
    expect(tester.binding.hasScheduledFrame, isFalse);

    accounts.complete();
    await finish(tester);

    expect(find.text('Loading chats…'), findsOneWidget);
    expect(tester.binding.hasScheduledFrame, isFalse);

    chats.complete();
    await tester.pumpAndSettle();

    expect(find.text('Late'), findsOneWidget);
  });

  testWidgets('moves nothing while the shared items are read', (tester) async {
    final content = Completer<SharedContent>();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: SharedContentLoader(
          content: content.future,
          onCancel: () {},
          builder: (content) => Text(content.text!),
        ),
      ),
    );
    await finish(tester);

    expect(find.text('Getting ready…'), findsOneWidget);
    expect(tester.binding.hasScheduledFrame, isFalse);

    content.complete(const SharedContent(id: 's', text: 'hello'));
    await tester.pumpAndSettle();

    expect(find.text('hello'), findsOneWidget);
  });

  testWidgets('narrows the chats to what the search matches', (tester) async {
    await open(tester, const SharedContent(id: 's', text: 'hello'));

    await tester.enterText(find.byType(SearchBar), 'old');
    await tester.pump();

    expect(find.text('Older'), findsOneWidget);
    expect(find.text('Newest'), findsNothing);
  });

  testWidgets('tells to sign in when no account can send', (tester) async {
    native.responses['share_accounts'] = {
      'accounts': [_account('a', isActive: true, needsSignIn: true)],
    };
    await open(tester, const SharedContent(id: 's', text: 'hello'));

    expect(find.text('Sign in to Meteor first, then share again.'), findsOne);
    expect(native.commandNames, isNot(contains('share_rooms')));
    await tester.tap(find.widgetWithText(FilledButton, 'Close'));
    await finish(tester);
    expect(hostCalls, ['cancel']);
  });

  testWidgets('shows the chats stored at once and then those of the server', (
    tester,
  ) async {
    final server = Completer<void>();
    native.responses['share_refresh_rooms'] =
        (Map<String, Object?> args) async {
          await server.future;
          return {
            'state': 'stored',
            'rooms': [
              _room('Newest', lastMessageAt: 300),
              _room('Joined elsewhere', lastMessageAt: 400),
            ],
          };
        };
    await open(tester, const SharedContent(id: 's', text: 'hello'));

    expect(find.text('Older'), findsOneWidget);
    expect(find.text('Joined elsewhere'), findsNothing);
    await tester.tap(find.text('Older'));
    await tester.pump();
    expect(sendButton(tester).onPressed, isNotNull);

    server.complete();
    await tester.pumpAndSettle();

    expect(find.text('Joined elsewhere'), findsOneWidget);
    expect(find.text('Older'), findsNothing);
    expect(sendButton(tester).onPressed, isNull);
  });

  testWidgets('keeps the chat picked that the server still has', (
    tester,
  ) async {
    final server = Completer<void>();
    native.responses['share_refresh_rooms'] =
        (Map<String, Object?> args) async {
          await server.future;
          return {
            'state': 'stored',
            'rooms': [_room('Newest', lastMessageAt: 300)],
          };
        };
    await open(tester, const SharedContent(id: 's', text: 'hello'));
    await tester.tap(find.text('Newest'));
    await tester.pump();

    server.complete();
    await tester.pumpAndSettle();

    expect(sendButton(tester).onPressed, isNotNull);
  });

  testWidgets('says nothing of a server out of reach when chats are stored', (
    tester,
  ) async {
    native.responses['share_refresh_rooms'] = _failure(HubErrorCode.network);
    await open(tester, const SharedContent(id: 's', text: 'hello'));

    expect(find.text('Newest'), findsOneWidget);
    expect(find.text("Couldn't load chats"), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    await tester.tap(find.text('Newest'));
    await tester.pump();
    expect(sendButton(tester).onPressed, isNotNull);
  });

  testWidgets('waits for the server when no chats are stored yet', (
    tester,
  ) async {
    final server = Completer<void>();
    native.responses['share_rooms'] = {
      'state': 'notFetched',
      'rooms': <Object?>[],
    };
    native.responses['share_refresh_rooms'] =
        (Map<String, Object?> args) async {
          await server.future;
          return {
            'state': 'stored',
            'rooms': [_room('Fetched', lastMessageAt: 100)],
          };
        };
    await open(
      tester,
      const SharedContent(id: 's', text: 'hello'),
      settles: false,
    );

    expect(find.text('Loading chats…'), findsOneWidget);
    expect(find.text('No chats'), findsNothing);
    expect(tester.binding.hasScheduledFrame, isFalse);

    server.complete();
    await tester.pumpAndSettle();

    expect(find.text('Fetched'), findsOneWidget);
  });

  testWidgets('offers to try again when no chats are stored and none come', (
    tester,
  ) async {
    var attempts = 0;
    native.responses['share_rooms'] = {
      'state': 'notFetched',
      'rooms': <Object?>[],
    };
    native.responses['share_refresh_rooms'] = (Map<String, Object?> _) =>
        ++attempts == 1
        ? _failure(HubErrorCode.network)
        : {
            'state': 'stored',
            'rooms': [_room('Fetched', lastMessageAt: 100)],
          };
    await open(tester, const SharedContent(id: 's', text: 'hello'));

    expect(find.text("Couldn't load chats"), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.textContaining('Open Meteor'), findsNothing);

    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(find.text('Fetched'), findsOneWidget);
  });

  testWidgets('shows how far the sending is and cancels it on request', (
    tester,
  ) async {
    final sending = Completer<void>();
    native.responses['share_send'] = (Map<String, Object?> _) async {
      await sending.future;
      return _failure(HubErrorCode.cancelled);
    };
    native.responses['share_cancel'] = (Map<String, Object?> _) {
      sending.complete();
      return null;
    };
    await open(tester, const SharedContent(id: 's', files: [_photo, _second]));
    await tester.tap(find.text('Newest'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Send'));
    await tester.pump();

    expect(find.text('Sending to Newest'), findsOneWidget);
    native.emit('share_progress', {
      'shareId': 'another',
      'sent': 2,
      'messages': 2,
      'transferredBytes': 0,
    });
    native.emit('share_progress', {
      'shareId': 's',
      'sent': 1,
      'messages': 2,
      'transferredBytes': 50,
      'totalBytes': 100,
    });
    await tester.pump();
    await tester.pump();
    expect(find.text('2 of 2'), findsOneWidget);
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      0.75,
    );

    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await finish(tester);

    expect(native.argsOf('share_cancel').single, {'shareId': 's'});
    expect(hostCalls, isEmpty);
    expect(find.text('Sending cancelled'), findsOneWidget);
    expect(
      find.text('1 of 2 sent. What was sent stays in the chat.'),
      findsOneWidget,
    );
    expect(outcomes(tester), {'photo.jpg': 'Sent', 'second.png': 'Not sent'});

    await tester.tap(find.widgetWithText(FilledButton, 'Close'));
    await finish(tester);
    expect(hostCalls, ['cancel']);
  });

  testWidgets('closes when the sending is cancelled before anything went', (
    tester,
  ) async {
    final sending = Completer<void>();
    native.responses['share_send'] = (Map<String, Object?> _) async {
      await sending.future;
      return _failure(HubErrorCode.cancelled);
    };
    native.responses['share_cancel'] = (Map<String, Object?> _) {
      sending.complete();
      return null;
    };
    await open(tester, const SharedContent(id: 's', files: [_photo, _second]));
    await tester.tap(find.text('Newest'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Send'));
    await tester.pump();
    native.emit('share_progress', {
      'shareId': 's',
      'sent': 0,
      'messages': 2,
      'transferredBytes': 50,
      'totalBytes': 100,
    });
    await tester.pump();

    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await finish(tester);

    expect(hostCalls, ['cancel']);
  });

  testWidgets('tells what went out before a failure, the text first', (
    tester,
  ) async {
    native.responses['share_send'] = (Map<String, Object?> _) {
      native.emit('share_progress', {
        'shareId': 's',
        'sent': 2,
        'messages': 3,
        'transferredBytes': 0,
      });
      return _failure(HubErrorCode.network);
    };
    await open(
      tester,
      const SharedContent(id: 's', text: 'look', files: [_photo, _second]),
    );
    await tester.tap(find.text('Newest'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Send'));
    await finish(tester);

    expect(find.text('Could not send'), findsOneWidget);
    expect(outcomes(tester), {
      'look': 'Sent',
      'photo.jpg': 'Sent',
      'second.png': 'Not sent',
    });
    expect(find.widgetWithText(FilledButton, 'Retry'), findsOneWidget);
  });

  testWidgets('keeps a failure on the sheet and sends again on retry', (
    tester,
  ) async {
    var attempts = 0;
    native.responses['share_send'] = (Map<String, Object?> _) =>
        ++attempts == 1 ? _failure(HubErrorCode.network) : null;
    await open(tester, const SharedContent(id: 's', text: 'hello'));
    await tester.tap(find.text('Newest'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Send'));
    await finish(tester);

    expect(find.text('Could not send'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(hostCalls, isEmpty);

    await tester.tap(find.widgetWithText(FilledButton, 'Retry'));
    await finish(tester);

    final sends = native.argsOf('share_send');
    expect(sends, hasLength(2));
    expect(sends.last, sends.first);
    expect(hostCalls, ['done']);
  });

  testWidgets('offers no retry once the account has to sign in again', (
    tester,
  ) async {
    native.responses['share_send'] = _failure(HubErrorCode.needsSignIn);
    await open(tester, const SharedContent(id: 's', text: 'hello'));
    await tester.tap(find.text('Newest'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Send'));
    await finish(tester);

    expect(find.text('Sign in to Meteor first, then share again.'), findsOne);
    expect(find.widgetWithText(FilledButton, 'Retry'), findsNothing);
    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await finish(tester);
    expect(hostCalls, ['cancel']);
  });

  testWidgets('offers no chats for content of which nothing can be sent', (
    tester,
  ) async {
    await open(tester, const SharedContent(id: 's', unreadableCount: 2));

    expect(find.text('2 files could not be read'), findsOneWidget);
    expect(find.text('Newest'), findsNothing);
    expect(find.widgetWithText(FilledButton, 'Send'), findsNothing);
  });
}
