import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';

const _english = Locale('en');
const _simplifiedChinese = Locale.fromSubtags(
  languageCode: 'zh',
  scriptCode: 'Hans',
);

void main() {
  test('every Chinese system locale resolves to the zh_Hans translation', () {
    for (final locale in const [
      Locale('zh'),
      Locale('zh', 'CN'),
      Locale('zh', 'SG'),
      Locale('zh', 'TW'),
      Locale('zh', 'HK'),
      Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
      Locale.fromSubtags(
        languageCode: 'zh',
        scriptCode: 'Hans',
        countryCode: 'CN',
      ),
      Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
      Locale.fromSubtags(
        languageCode: 'zh',
        scriptCode: 'Hant',
        countryCode: 'TW',
      ),
      Locale.fromSubtags(
        languageCode: 'zh',
        scriptCode: 'Hant',
        countryCode: 'HK',
      ),
    ]) {
      final resolved = resolveAppLocale(AppLanguage.system, [locale]);
      expect(resolved, _simplifiedChinese, reason: '$locale');
      final strings = lookupAppLocalizations(resolved);
      expect(strings.localeName, 'zh_Hans', reason: '$locale');
      expect(strings.cancel, '取消', reason: '$locale');
    }
    expect(
      resolveAppLocale(AppLanguage.system, const [Locale('ja')]),
      _english,
    );
  });

  test('a later system locale counts when the earlier ones have no '
      'translation', () {
    expect(
      resolveAppLocale(AppLanguage.system, const [
        Locale('ja'),
        Locale('zh', 'TW'),
      ]),
      _simplifiedChinese,
    );
    expect(
      resolveAppLocale(AppLanguage.system, const [
        Locale('ja'),
        Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
        Locale('en'),
      ]),
      _simplifiedChinese,
    );
    expect(
      resolveAppLocale(AppLanguage.system, const [
        Locale('en', 'GB'),
        Locale('zh', 'CN'),
      ]),
      _english,
    );
  });

  test('the app offers English and zh_Hans, and never bare zh', () {
    expect(appSupportedLocales, const [_english, _simplifiedChinese]);
  });

  test('an explicit language ignores the system locales', () {
    expect(
      resolveAppLocale(AppLanguage.english, const [Locale('zh', 'CN')]),
      _english,
    );
    expect(
      resolveAppLocale(AppLanguage.simplifiedChinese, const [Locale('en')]),
      _simplifiedChinese,
    );
  });

  test('zh_Hans takes the translation from its base language', () {
    expect(lookupAppLocalizations(_simplifiedChinese).cancel, '取消');
    expect(lookupAppLocalizations(const Locale('zh')).cancel, '取消');
  });

  testWidgets('Material widgets are localized in Simplified Chinese', (
    tester,
  ) async {
    late MaterialLocalizations material;
    late AppLocalizations app;
    await tester.pumpWidget(
      MaterialApp(
        locale: AppLanguage.simplifiedChinese.locale,
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: Builder(
          builder: (context) {
            material = MaterialLocalizations.of(context);
            app = context.l10n;
            return const SizedBox();
          },
        ),
      ),
    );

    expect(material.okButtonLabel, '确定');
    expect(material.copyButtonLabel, '复制');
    expect(app.localeName, 'zh_Hans');
  });
}
