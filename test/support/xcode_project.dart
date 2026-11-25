import 'dart:io';

/// What [setting] is for each configuration of each target of [project], as
/// `target (configuration)`: the target's own value, or else the project's.
Map<String, String?> xcodeTargetSettings(String project, String setting) {
  final source = File(project).readAsStringSync();
  final own = <String, String?>{
    for (final configuration in RegExp(
      r'(\w{24}) /\* \w+ \*/ = \{\s*isa = XCBuildConfiguration;'
      r'.*?buildSettings = \{(.*?)\n\t\t\t\};',
      dotAll: true,
    ).allMatches(source))
      configuration[1]!: RegExp('\\b$setting = ([^;]+);')
          .firstMatch(configuration[2]!)?[1],
  };
  final lists = RegExp(
    r'/\* Build configuration list for (PBXProject|PBX\w+Target) "([^"]+)" \*/'
    r' = \{.*?buildConfigurations = \((.*?)\);',
    dotAll: true,
  ).allMatches(source);
  Map<String, String?> configurations(RegExpMatch list) => {
    for (final entry in RegExp(r'(\w{24}) /\* (\w+) \*/').allMatches(list[3]!))
      entry[2]!: own[entry[1]!],
  };
  final ofProject = configurations(
    lists.singleWhere((list) => list[1] == 'PBXProject'),
  );
  return {
    for (final list in lists.where((list) => list[1] != 'PBXProject'))
      for (final MapEntry(key: name, :value) in configurations(list).entries)
        '${list[2]} ($name)': value ?? ofProject[name],
  };
}
