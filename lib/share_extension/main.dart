import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/shared_content.dart';
import 'package:meteor/pages/app_lock/app_lock_screen.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';
import 'package:meteor/services/app_lock/app_lock_store.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/share_extension/share_host.dart';
import 'package:meteor/share_extension/share_sheet.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/widgets/avatar.dart';

/// Entry of the iOS and macOS share extensions: only the sheet that picks a
/// chat and sends, in a process of its own in which no account runs.
Future<void> runShareExtension() async {
  WidgetsFlutterBinding.ensureInitialized();
  MeteorNative.initialize();
  const host = ShareHost();
  final dataDir = await host.dataDir();
  final settings = AppSettingsController(dataDir: dataDir);
  await settings.load();
  final hub = ShareHub(dataDir);
  final appLock = AppLockController(
    store: AppLockStore(dataDir),
    system: const PinOnlyAppLockSystem(),
  );
  await appLock.load();
  runApp(
    ShareExtensionApp(
      settings: settings,
      appLock: appLock,
      onCancel: host.cancel,
      child: SharedContentLoader(
        content: host.load(),
        onCancel: host.cancel,
        builder: (content) => ShareSheet(
          hub: hub,
          host: host,
          content: content,
          onAccountSelected: (accountId) =>
              Avatar.fetcher = _avatarsOf(hub, accountId),
        ),
      ),
    ),
  );
}

AvatarFetcher _avatarsOf(ShareHub hub, String accountId) =>
    ({
      required roomId,
      required avatarUrl,
      required width,
      required height,
    }) async {
      final path = await hub.avatar(accountId, avatarUrl);
      return path == null ? null : File(path).readAsBytes();
    };

/// The look and language the user picked in the app, around [child].
class ShareExtensionApp extends StatelessWidget {
  const ShareExtensionApp({
    required this.settings,
    required this.child,
    this.appLock,
    this.onCancel,
    super.key,
  });

  final AppSettingsController settings;
  final Widget child;

  /// With a locked one the PIN is asked for before [child] is built, so the
  /// chats are not listed to whoever shares from an unlocked phone.
  final AppLockController? appLock;
  final VoidCallback? onCancel;

  ThemeData _theme(Brightness brightness) => buildAppTheme(
    colorScheme: buildAppColorScheme(
      seedColor: settings.themeSeedColor,
      brightness: brightness,
      usePureBackground: settings.usePureBackground,
    ),
  );

  @override
  Widget build(BuildContext context) => MaterialApp(
    home: switch (appLock) {
      null => child,
      final appLock => AppLockScope(
        controller: appLock,
        child: _LockedUntilPin(onCancel: onCancel, child: child),
      ),
    },
    theme: _theme(Brightness.light),
    darkTheme: _theme(Brightness.dark),
    themeMode: settings.themeMode,
    locale: settings.language.locale,
    localizationsDelegates: appLocalizationsDelegates,
    supportedLocales: appSupportedLocales,
    debugShowCheckedModeBanner: false,
  );
}

class _LockedUntilPin extends StatelessWidget {
  const _LockedUntilPin({required this.onCancel, required this.child});

  final VoidCallback? onCancel;
  final Widget child;

  @override
  Widget build(BuildContext context) => AppLockScope.of(context).isLocked
      ? AppLockScreen(onCancel: onCancel)
      : child;
}

/// Waits for the shared items to be read, which the sheet is drawn over.
class SharedContentLoader extends StatelessWidget {
  const SharedContentLoader({
    required this.content,
    required this.onCancel,
    required this.builder,
    super.key,
  });

  final Future<SharedContent> content;
  final VoidCallback onCancel;
  final Widget Function(SharedContent content) builder;

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: content,
    builder: (context, snapshot) {
      final content = snapshot.data;
      if (content != null) {
        return builder(content);
      }
      return Scaffold(
        appBar: AppBar(
          leading: CloseButton(onPressed: onCancel),
          title: Text(context.l10n.shareTitle),
        ),
        body: snapshot.hasError
            ? Center(child: Text(context.l10n.shareNothingToSend))
            : const ShareWaiting(),
      );
    },
  );
}
