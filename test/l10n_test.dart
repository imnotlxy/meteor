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
  test('Chinese system locales resolve to the zh_Hans translation', () {
    for (final locale in const [
      Locale('zh'),
      Locale('zh', 'CN'),
      Locale('zh', 'SG'),
    ]) {
      expect(
        resolveAppLocale(AppLanguage.system, [locale]),
        _simplifiedChinese,
      );
    }
    expect(
      resolveAppLocale(AppLanguage.system, const [Locale('ja')]),
      _english,
    );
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

  test('bare zh does not carry the Simplified Chinese translation', () {
    expect(lookupAppLocalizations(_simplifiedChinese).cancel, '取消');
    expect(lookupAppLocalizations(const Locale('zh')).cancel, 'Cancel');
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
