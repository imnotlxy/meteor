import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/src/bindings/bindings.dart';

/// Caches the signed-in user's account profile so pages can render it
/// instantly on entry instead of waiting for a fresh Rust round-trip each visit.
class AccountInfoStore {
  AccountInfoStore._() {
    AccountInfoResponse.rustSignalStream.listen((signalPack) {
      final profile = signalPack.message.toUiModel();
      if (profile != null) {
        _profile = profile;
      }
    });
    UpdateAccountProfileResponse.rustSignalStream.listen((signalPack) {
      if (signalPack.message.success) {
        final profile = signalPack.message.toUiModel();
        if (profile != null) {
          _profile = profile;
        }
      }
    });
    LogoutResponse.rustSignalStream.listen((signalPack) {
      if (signalPack.message.success) {
        _profile = null;
      }
    });
  }

  static final AccountInfoStore instance = AccountInfoStore._();

  AccountProfile? _profile;

  AccountProfile? get profile => _profile;
}
