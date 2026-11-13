import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/services/native/hub.dart';

void main() {
  final english = lookupAppLocalizations(const Locale('en'));
  final chinese = lookupAppLocalizations(
    const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
  );

  test('describeHubError has a non-empty wording for every code', () {
    for (final l10n in [english, chinese]) {
      // Nobody is left to read that a command they cancelled was cancelled.
      final shown = HubErrorCode.values.where(
        (code) => code != HubErrorCode.cancelled,
      );
      final descriptions = {
        for (final code in shown)
          describeHubError(l10n, HubException('raw', code: code)),
      };
      expect(descriptions, hasLength(shown.length));
      expect(descriptions, everyElement(isNotEmpty));
    }
  });

  test('describeHubError never shows the raw details', () {
    const error = HubException(
      'error sending request for url (https://matrix.example.org)',
      code: HubErrorCode.network,
    );

    expect(describeHubError(english, error), 'No network connection');
    expect(describeHubError(chinese, error), '网络连接不可用');
  });

  group('hubErrorMessage', () {
    test('appends the category to the action', () {
      const error = HubException('M_FORBIDDEN', code: HubErrorCode.forbidden);

      expect(
        hubErrorMessage(english, 'Could not pin message', error),
        'Could not pin message: Not allowed',
      );
      expect(hubErrorMessage(chinese, '无法置顶消息', error), '无法置顶消息：没有权限');
    });

    test('shows only the action when the category is unknown', () {
      const error = HubException('Room timeline is not available');

      expect(
        hubErrorMessage(english, 'Could not pin message', error),
        'Could not pin message',
      );
      expect(
        hubErrorCodeMessage(english, 'Could not pin message', null),
        'Could not pin message',
      );
    });
  });

  test('tells an account in use from a failure of the disk', () {
    expect(HubErrorCode.fromWire('accountInUse'), HubErrorCode.accountInUse);
    expect(
      describeHubErrorCode(english, HubErrorCode.accountInUse),
      english.errorAccountInUse,
    );
  });

  test('asHubException wraps foreign errors as unknown', () {
    const hubError = HubException('raw', code: HubErrorCode.server);
    expect(asHubException(hubError), same(hubError));

    final wrapped = asHubException(StateError('boom'));
    expect(wrapped.code, HubErrorCode.unknown);
    expect(wrapped.details, contains('boom'));
  });

  group('describeLoginError', () {
    test('names the account a login should have been', () {
      expect(
        describeLoginError(
          english,
          english.loginFailed,
          HubErrorCode.wrongAccount,
          signInAgainAs: '@me:example.org',
        ),
        "This is a different account. "
        'Sign in as @me:example.org.',
      );
    });

    test('explains rejected credentials', () {
      expect(
        describeLoginError(
          english,
          english.loginFailed,
          HubErrorCode.incorrectPassword,
        ),
        english.loginIncorrectCredentials,
      );
    });

    test('does not blame the credentials for what else a server refuses', () {
      for (final (code, wording) in [
        (HubErrorCode.forbidden, english.loginServerRefused),
        (HubErrorCode.userDeactivated, english.errorUserDeactivated),
        (HubErrorCode.userLocked, english.errorUserLocked),
      ]) {
        expect(
          describeLoginError(english, english.loginServerUnreachable, code),
          wording,
        );
      }
    });

    test('explains missing sliding sync support', () {
      expect(
        describeLoginError(
          english,
          english.loginFailed,
          HubErrorCode.unsupported,
        ),
        english.loginSlidingSyncUnsupported,
      );
    });

    test('falls back to the action and category', () {
      expect(
        describeLoginError(english, english.loginFailed, HubErrorCode.timeout),
        'Login failed: The request timed out',
      );
    });
  });

  test('the login form names what is wrong with a server address', () {
    for (final (code, wording) in [
      (HubErrorCode.invalidServerAddress, english.errorInvalidServerAddress),
      (HubErrorCode.serverNotFound, english.errorServerNotFound),
      (HubErrorCode.notMatrixServer, english.errorNotMatrixServer),
    ]) {
      expect(
        describeLoginError(english, english.loginServerUnreachable, code),
        wording,
      );
    }
  });

  test('a lookup that would give up HTTPS unasked says so', () {
    expect(
      describeHubErrorCode(english, HubErrorCode.insecureDiscovery),
      english.errorInsecureDiscovery,
    );
  });

  test('sync names what it lacks, unlike a generic unsupported feature', () {
    expect(
      describeSyncError(chinese, HubErrorCode.unsupported),
      chinese.loginSlidingSyncUnsupported,
    );
    expect(
      describeSyncError(chinese, HubErrorCode.network),
      chinese.errorNetwork,
    );
  });
}
