import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

/// Guards how Android reaches Meteor's one `MainActivity`. The launcher's icon
/// starts it directly, while the package's launch intent, which notifications
/// of messages and other apps use, resolves to the `INFO` activity first and
/// goes through `PackageLaunchActivity`, which hands it to the running
/// activity even when another one, such as the browser of a sign-in, is above
/// it. Without that, Android starts a second `MainActivity` with a Flutter
/// engine of its own. Links and shares go the same way, and calls go to it
/// directly, as nothing in between could show over the lock screen. All of
/// them start it with the launcher's intent (`MainLaunch.kt`), so that the
/// icon resumes a task they started as it is.
void main() {
  const android = 'http://schemas.android.com/apk/res/android';
  const appManifest = 'android/app/src/main/AndroidManifest.xml';
  const appSources = 'android/app/src/main/kotlin/cc/lxy/meteor';

  final manifests = [
    appManifest,
    for (final package in Directory('packages').listSync())
      '${package.path}/android/src/main/AndroidManifest.xml',
  ].where((path) => File(path).existsSync()).toList();

  Iterable<XmlElement> activities() => [
    for (final path in manifests)
      ...XmlDocument.parse(File(path).readAsStringSync())
          .findAllElements('activity'),
  ];

  String? attribute(XmlElement element, String name) =>
      element.getAttribute(name, namespaceUri: android);

  List<String> activitiesFor(String category) => [
    for (final activity in activities())
      for (final filter in activity.findElements('intent-filter'))
        if (filter
                .findElements('action')
                .any(
                  (it) => attribute(it, 'name') == 'android.intent.action.MAIN',
                ) &&
            filter
                .findElements('category')
                .any((it) => attribute(it, 'name') == category))
          attribute(activity, 'name')!,
  ];

  test('the launcher starts MainActivity and nothing else', () {
    expect(activitiesFor('android.intent.category.LAUNCHER'), [
      '.MainActivity',
    ]);
  });

  test('the package launch intent goes through PackageLaunchActivity', () {
    expect(activitiesFor('android.intent.category.INFO'), [
      '.PackageLaunchActivity',
    ]);
  });

  test(
    'PackageLaunchActivity leaves nothing behind and shows the splash at once',
    () {
      final forwarder = activities().singleWhere(
        (it) => attribute(it, 'name') == '.PackageLaunchActivity',
      );
      expect(attribute(forwarder, 'exported'), 'true');
      expect(attribute(forwarder, 'noHistory'), 'true');
      expect(attribute(forwarder, 'excludeFromRecents'), 'true');
      expect(attribute(forwarder, 'taskAffinity'), '');
      expect(attribute(forwarder, 'theme'), '@style/LaunchTheme');
    },
  );

  test('only the launcher starts MainActivity directly', () {
    final main = activities().singleWhere(
      (it) => attribute(it, 'name') == '.MainActivity',
    );
    expect(main.findElements('intent-filter'), hasLength(1));
    final forwarder = activities().singleWhere(
      (it) => attribute(it, 'name') == '.PackageLaunchActivity',
    );
    final forwarded = [
      for (final filter in forwarder.findElements('intent-filter'))
        for (final action in filter.findElements('action'))
          attribute(action, 'name'),
    ];
    expect(forwarded, contains('android.intent.action.VIEW'));
    for (final source in ['PackageLaunchActivity.kt', 'ShareActivity.kt']) {
      expect(
        File('$appSources/$source').readAsStringSync(),
        contains('MainLaunch.of('),
        reason: source,
      );
    }
    final launch = File('$appSources/MainLaunch.kt').readAsStringSync();
    for (final flag in [
      'FLAG_ACTIVITY_NEW_TASK',
      'FLAG_ACTIVITY_CLEAR_TOP',
      'FLAG_ACTIVITY_SINGLE_TOP',
    ]) {
      expect(launch, contains('Intent.$flag'));
    }
  });

  test('calls start MainActivity directly, as the launcher does', () {
    final telecom = Directory(
      'packages/meteor_telecom/android/src/main/kotlin',
    );
    final launching = [
      for (final file in telecom.listSync(recursive: true))
        if (file is File &&
            file.readAsStringSync().contains('getLaunchIntentForPackage'))
          file.path,
    ];
    expect(launching, isEmpty);
    final notifications = File(
      '${telecom.path}/cc/lxy/meteor/telecom/CallNotifications.kt',
    ).readAsStringSync();
    final start = notifications.indexOf('fun showing(');
    final showing = notifications.substring(
      start,
      notifications.indexOf('fun ', start + 1),
    );
    expect(showing, contains('Intent(Intent.ACTION_MAIN)'));
    expect(showing, contains('.addCategory(Intent.CATEGORY_LAUNCHER)'));
  });
}
