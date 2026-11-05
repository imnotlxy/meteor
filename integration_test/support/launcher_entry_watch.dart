import 'package:dbus/dbus.dart';

/// Listens on the session bus for the Unity LauncherEntry `Update` signals a
/// desktop's launcher would get.
class LauncherEntryWatch {
  LauncherEntryWatch._();

  final List<DBusSignal> updates = [];

  /// Returns once subscribed, so that no signal after this is missed.
  static Future<LauncherEntryWatch> start(DBusClient bus) async {
    final watch = LauncherEntryWatch._();
    DBusSignalStream(
      bus,
      interface: 'com.canonical.Unity.LauncherEntry',
      name: 'Update',
    ).listen(watch.updates.add);
    // Answered after the subscription above, so it is in place by now.
    await bus.getId();
    return watch;
  }

  Map<String, DBusValue>? get _latest =>
      updates.isEmpty ? null : updates.last.values[1].asStringVariantDict();

  int? get count => _latest?['count']?.asInt64();

  bool? get isCountVisible => _latest?['count-visible']?.asBoolean();

  Set<String> get appUris =>
      updates.map((update) => update.values[0].asString()).toSet();

  /// How many updates only said again what the one before had said.
  int get repeatedCounts {
    final counts = [
      for (final update in updates)
        update.values[1].asStringVariantDict()['count']!.asInt64(),
    ];
    var repeated = 0;
    for (var i = 1; i < counts.length; i++) {
      if (counts[i] == counts[i - 1]) repeated++;
    }
    return repeated;
  }
}
