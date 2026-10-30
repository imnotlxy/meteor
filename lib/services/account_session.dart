/// Identifies the signed-in session that account-scoped caches belong to.
///
/// [end] runs on every logout. An async load captures [current] before it
/// starts and drops its result once [isCurrent] turns false, so a request
/// that was still in flight at logout can neither refill a cleared cache nor
/// disturb the bookkeeping of a request made by whichever account signs in
/// next.
final class AccountSession {
  const AccountSession._(this._generation);

  static int _currentGeneration = 0;

  static AccountSession get current => AccountSession._(_currentGeneration);

  static void end() => _currentGeneration++;

  final int _generation;

  bool get isCurrent => _generation == _currentGeneration;
}
