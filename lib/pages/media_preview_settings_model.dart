import 'package:meteor/models/media_preview_config.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/page_model.dart';

/// The two settings of the media preview page, each saved on its own.
enum MediaPreviewSetting { previews, invites }

/// The account's media preview settings as the user changes them.
///
/// What the user chose shows from the tap until sync brings the change
/// back, so that the choice does not jump back meanwhile. A setting that is
/// being saved takes no other choice, and one that could not be saved goes
/// back to what the account has and keeps why under [failureOf].
class MediaPreviewSettingsModel extends PageModel<Never> {
  MediaPreviewSettingsModel(this._policy) {
    _policy.config.addListener(_settleChoices);
    if (_policy.config.value == null) {
      _policy.reload();
    }
  }

  final MediaPreviewPolicy _policy;
  final Map<MediaPreviewSetting, HubException> _failures = {};
  MediaPreviewMode? _chosenMode;
  bool? _chosenHidesAvatars;

  late final PendingChanges<MediaPreviewSetting> saving = pendingChanges();

  /// `null` until the account's settings are known.
  MediaPreviewConfig? get config => _policy.config.value;

  MediaPreviewMode? get mode => _chosenMode ?? config?.mediaPreviews;

  bool? get hidesInviteAvatars =>
      _chosenHidesAvatars ?? config?.hidesInviteAvatars;

  /// Why the last save of [setting] failed, unless the session ended, which
  /// needs no saying.
  HubException? failureOf(MediaPreviewSetting setting) => _failures[setting];

  void chooseMode(MediaPreviewMode mode) => _save(
    MediaPreviewSetting.previews,
    choose: () => _chosenMode = mode,
    forget: () => _chosenMode = null,
    save: () => _policy.setMediaPreviews(mode),
  );

  void chooseHidesInviteAvatars(bool hides) => _save(
    MediaPreviewSetting.invites,
    choose: () => _chosenHidesAvatars = hides,
    forget: () => _chosenHidesAvatars = null,
    save: () => _policy.setHidesInviteAvatars(hides),
  );

  Future<void> _save(
    MediaPreviewSetting setting, {
    required void Function() choose,
    required void Function() forget,
    required Future<void> Function() save,
  }) async {
    if (saving.contains(setting)) {
      return;
    }
    choose();
    _failures.remove(setting);
    final outcome = await saving.run(setting, save);
    final error = outcome.error;
    if (error == null && !outcome.sessionEnded) {
      return;
    }
    update(() {
      forget();
      if (error != null) {
        _failures[setting] = error;
      }
    });
  }

  void _settleChoices() {
    final config = this.config;
    if (config == null) {
      return;
    }
    update(() {
      if (config.mediaPreviews == _chosenMode) _chosenMode = null;
      if (config.hidesInviteAvatars == _chosenHidesAvatars) {
        _chosenHidesAvatars = null;
      }
    });
  }

  @override
  void dispose() {
    _policy.config.removeListener(_settleChoices);
    super.dispose();
  }
}
