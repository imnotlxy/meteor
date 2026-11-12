import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/account_summary.dart';
import 'package:meteor/services/app_lock/sign_out_everywhere.dart';

void main() {
  late List<AccountSummary> accounts;
  late List<String> steps;

  setUp(() => steps = []);

  /// Signing out brings the next account that still runs to the front, as
  /// the hub does.
  Future<void> signOutActive() async {
    final active = accounts.firstWhere((account) => account.isActive);
    steps.add('signOut ${active.id}');
    accounts = [
      for (final account in accounts)
        if (account.id != active.id) account,
    ];
    final next = accounts.indexWhere((account) => !account.needsSignIn);
    if (next >= 0) {
      accounts[next] = _account(accounts[next].id, isActive: true);
    }
  }

  Future<void> removeAccount(String id) async {
    steps.add('remove $id');
    accounts = [
      for (final account in accounts)
        if (account.id != id) account,
    ];
  }

  Future<void> run({
    Future<void> Function()? signOut,
    Future<void> Function(String id)? remove,
  }) => signOutEverywhere(
    listAccounts: () async => accounts,
    signOutActive: signOut ?? signOutActive,
    removeAccount: remove ?? removeAccount,
  );

  test('nothing is done without accounts', () async {
    accounts = [];

    await run();

    expect(steps, isEmpty);
  });

  test('every running account is signed out, the one in front first', () async {
    accounts = [_account('a'), _account('b', isActive: true), _account('c')];

    await run();

    expect(steps, ['signOut b', 'signOut a', 'signOut c']);
    expect(accounts, isEmpty);
  });

  test('accounts that lost their session are removed', () async {
    accounts = [
      _account('a', isActive: true),
      _account('b', needsSignIn: true),
      _account('c', isActive: false, needsSignIn: true),
    ];

    await run();

    expect(steps, ['signOut a', 'remove b', 'remove c']);
    expect(accounts, isEmpty);
  });

  test('an account in front that lost its session is removed', () async {
    accounts = [_account('a', isActive: true, needsSignIn: true)];

    await run();

    expect(steps, ['remove a']);
  });

  test('a sign-out that leaves the account ends the loop', () async {
    accounts = [_account('a', isActive: true)];

    await expectLater(
      run(signOut: () async => steps.add('signOut')),
      throwsA(isA<SignOutIncompleteException>()),
    );
    expect(steps, ['signOut']);
  });

  test('a removal that leaves the account ends the loop', () async {
    accounts = [_account('a', needsSignIn: true)];

    await expectLater(
      run(remove: (id) async => steps.add('remove $id')),
      throwsA(isA<SignOutIncompleteException>()),
    );
    expect(steps, ['remove a']);
  });

  test('accounts that neither run in front nor wait for a login end it', () {
    accounts = [_account('a')];

    expect(run(), throwsA(isA<SignOutIncompleteException>()));
  });
}

AccountSummary _account(
  String id, {
  bool isActive = false,
  bool needsSignIn = false,
}) => AccountSummary(
  id: id,
  userId: '@$id:example.org',
  homeserverUrl: 'https://example.org',
  isActive: isActive,
  needsSignIn: needsSignIn,
);
