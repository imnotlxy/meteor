import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/shared_content.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/services/incoming_shares.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/shared_content');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<String> finished;
  late List<({String roomId, String text})> composed;

  IncomingShares answerListen(List<Map<String, Object?>> waiting) {
    finished = [];
    composed = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'listen':
          return waiting;
        case 'finish':
          finished.add(call.arguments as String);
          return null;
      }
      fail('unexpected ${call.method}');
    });
    return IncomingShares(
      channel: channel,
      appendToComposer: (roomId, text) async =>
          composed.add((roomId: roomId, text: text)),
    );
  }

  Future<void> pushFromPlatform(String method, Object? arguments) async {
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(MethodCall(method, arguments)),
      (_) {},
    );
  }

  Map<String, Object?> fileShare(String id, List<String> names) => {
    'id': id,
    'text': null,
    'files': [
      for (final name in names)
        {'path': '/cache/$id/$name', 'name': name, 'mimeType': null, 'size': 3},
    ],
    'unreadableCount': 0,
  };

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('the share the app was launched with waits for a room', () async {
    final shares = answerListen([
      {'id': 'launch', 'text': 'https://a.example'},
    ]);

    await shares.listen();

    expect(shares.pending.value?.id, 'launch');
    expect(shares.pending.value?.text, 'https://a.example');
    expect(finished, isEmpty);
  });

  test('a newer share replaces the pending one, which is finished', () async {
    final shares = answerListen([
      fileShare('first', ['a.png']),
    ]);
    await shares.listen();

    await pushFromPlatform('receive', fileShare('second', ['b.png', 'c.pdf']));

    expect(shares.pending.value?.id, 'second');
    expect(shares.pending.value?.files.map((file) => file.name), [
      'b.png',
      'c.pdf',
    ]);
    expect(finished, ['first']);
  });

  test(
    'of the shares waiting before Dart listened, older ones are finished',
    () async {
      final shares = answerListen([
        fileShare('older', ['a.png']),
        fileShare('newer', ['b.png']),
      ]);

      await shares.listen();
      await pumpEventQueue();

      expect(shares.pending.value?.id, 'newer');
      expect(finished, ['older']);
    },
  );

  test('text goes into the composer of the room picked for it', () async {
    final shares = answerListen([
      {'id': 'link', 'text': '  see this  '},
    ]);
    await shares.listen();

    await shares.deliver(
      shares.pending.value!,
      accountId: 'account',
      roomId: '!room:example.org',
      drafts: AccountScope.forTesting.drafts,
    );

    expect(composed, [(roomId: '!room:example.org', text: 'see this')]);
    expect(shares.pending.value, isNull);
    expect(shares.delivered.value, isNull);
    expect(finished, ['link']);
  });

  test('files wait for the chat page of the room they went to', () async {
    final shares = answerListen([
      fileShare('files', ['a.png']),
    ]);
    await shares.listen();
    final content = shares.pending.value!;

    await shares.deliver(
      content,
      accountId: 'one',
      roomId: '!room:a',
      drafts: AccountScope.forTesting.drafts,
    );

    expect(shares.pending.value, isNull);
    expect(shares.takeDelivered(accountId: 'two', roomId: '!room:a'), isNull);
    expect(shares.takeDelivered(accountId: 'one', roomId: '!room:b'), isNull);
    expect(
      shares.takeDelivered(accountId: 'one', roomId: '!room:a'),
      same(content),
    );
    expect(shares.delivered.value, isNull);
    expect(finished, isEmpty, reason: 'the chat page finishes them once sent');
  });

  test('discarding drops the pending share and its files', () async {
    final shares = answerListen([
      fileShare('dropped', ['a.png']),
    ]);
    await shares.listen();

    await shares.discard();

    expect(shares.pending.value, isNull);
    expect(finished, ['dropped']);
  });

  test('without a runner nothing is finished', () async {
    final shares = IncomingShares(channel: channel);
    await shares.listen();
    shares.receive(const SharedContent(id: 'local', text: 'hi'));

    await shares.discard();

    expect(shares.pending.value, isNull);
  });
}
