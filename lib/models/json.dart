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

/// Decodes a camelCase enum variant name emitted by serde.
T enumFromJson<T extends Enum>(List<T> values, String name) {
  return values.firstWhere((value) => value.name == name);
}
