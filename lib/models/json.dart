/// Small helpers for decoding the camelCase JSON produced by the Rust hub.
typedef JsonMap = Map<String, Object?>;

extension JsonMapReading on JsonMap {
  String string(String key) => this[key] as String;

  String? stringOrNull(String key) => this[key] as String?;

  bool boolean(String key) => this[key] as bool;

  bool? booleanOrNull(String key) => this[key] as bool?;

  int integer(String key) => this[key] as int;

  int? integerOrNull(String key) => this[key] as int?;

  /// JSON does not tell whole doubles from integers, so either may arrive.
  double? doubleOrNull(String key) => (this[key] as num?)?.toDouble();

  JsonMap? mapOrNull(String key) => this[key] as JsonMap?;

  List<T> list<T>(String key, T Function(JsonMap) decode) {
    return (this[key] as List<Object?>)
        .map((item) => decode(item as JsonMap))
        .toList();
  }

  List<String> stringList(String key) {
    return (this[key] as List<Object?>).cast<String>();
  }

  List<int> intList(String key) {
    return (this[key] as List<Object?>).cast<int>();
  }
}

/// Decodes the variant name of an enum the hub defines.
///
/// For enums mirroring a closed Rust enum. Whatever a server sends has been
/// mapped to one of its variants in Rust by then, so that an unknown name here
/// means the two halves of one build disagree, which should fail loudly.
T enumFromJson<T extends Enum>(List<T> values, String name) {
  return values.firstWhere((value) => value.name == name);
}

/// Decodes a variant name like [enumFromJson], or `null` when it is absent or
/// unknown.
///
/// For what is shown as a list or a timeline, where one value that cannot be
/// told must not take the rest down with it, and for fields without a value:
/// callers fall back on a variant meaning as much with `??`.
T? enumFromJsonOrNull<T extends Enum>(List<T> values, String? name) {
  for (final value in values) {
    if (value.name == name) {
      return value;
    }
  }
  return null;
}
