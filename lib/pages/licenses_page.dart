import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/rust_licenses.dart';
import 'package:meteor/services/sound_licenses.dart';
import 'package:meteor/widgets/content_width.dart';
import 'package:meteor/widgets/settings_group.dart';

/// The licenses in [LicenseRegistry] of the sounds, Dart packages and Rust
/// crates the app is made of, each kind in a group of its own, as a package
/// of one may share its name with one of another.
class LicensesPage extends StatefulWidget {
  const LicensesPage({super.key});

  @override
  State<LicensesPage> createState() => _LicensesPageState();
}

enum _Origin { sounds, dartPackages, rustCrates }

typedef _Packages = SplayTreeMap<String, List<LicenseEntry>>;

Future<Map<_Origin, _Packages>> _collectLicenses() async {
  final byOrigin = {
    for (final origin in _Origin.values)
      origin: _Packages((a, b) {
        final order = a.toLowerCase().compareTo(b.toLowerCase());
        return order != 0 ? order : a.compareTo(b);
      }),
  };
  await for (final entry in LicenseRegistry.licenses) {
    final origin = switch (entry) {
      SoundLicenseEntry() => _Origin.sounds,
      RustLicenseEntry() => _Origin.rustCrates,
      _ => _Origin.dartPackages,
    };
    for (final package in entry.packages) {
      byOrigin[origin]!.putIfAbsent(package, () => []).add(entry);
    }
  }
  return byOrigin;
}

class _LicensesPageState extends State<LicensesPage> {
  late final Future<Map<_Origin, _Packages>> _licenses = _collectLicenses();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.aboutLicenses)),
      body: FutureBuilder(
        future: _licenses,
        builder: (context, snapshot) {
          final licenses = snapshot.data;
          if (licenses == null) {
            return const Center(child: CircularProgressIndicator());
          }
          return SettingsSliverView(
            slivers: [
              for (final MapEntry(key: origin, value: packages)
                  in licenses.entries)
                if (packages.isNotEmpty)
                  _PackageGroup(
                    title: switch (origin) {
                      _Origin.sounds => l10n.licensesSounds,
                      _Origin.dartPackages => l10n.licensesDartPackages,
                      _Origin.rustCrates => l10n.licensesRustCrates,
                    },
                    packages: packages.entries.toList(),
                  ),
            ],
          );
        },
      ),
    );
  }
}

class _PackageGroup extends StatelessWidget {
  const _PackageGroup({required this.title, required this.packages});

  final String title;
  final List<MapEntry<String, List<LicenseEntry>>> packages;

  @override
  Widget build(BuildContext context) {
    return SliverSettingsGroup(
      title: title,
      itemCount: packages.length,
      itemBuilder: (context, index) {
        final MapEntry(key: name, value: entries) = packages[index];
        return ListTile(
          title: Text(name),
          subtitle: Text(context.l10n.licensesCount(entries.length)),
          trailing: const Icon(Icons.chevron_right),
          onTap: () {
            Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) =>
                    _PackageLicensesPage(name: name, entries: entries),
              ),
            );
          },
        );
      },
    );
  }
}

/// The license texts of one package, one after another.
class _PackageLicensesPage extends StatefulWidget {
  const _PackageLicensesPage({required this.name, required this.entries});

  final String name;
  final List<LicenseEntry> entries;

  @override
  State<_PackageLicensesPage> createState() => _PackageLicensesPageState();
}

/// The paragraphs of all texts, a null between two texts.
List<LicenseParagraph?> _paragraphsOf(List<LicenseEntry> entries) => [
  for (final (index, entry) in entries.indexed) ...[
    if (index > 0) null,
    ...entry.paragraphs,
  ],
];

class _PackageLicensesPageState extends State<_PackageLicensesPage> {
  /// Some packages, such as those of the engine, hold hundreds of texts.
  late final Future<List<LicenseParagraph?>> _paragraphs = compute(
    _paragraphsOf,
    widget.entries,
  );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.name)),
      body: FutureBuilder(
        future: _paragraphs,
        builder: (context, snapshot) {
          final paragraphs = snapshot.data;
          if (paragraphs == null) {
            return const Center(child: CircularProgressIndicator());
          }
          return ContentWidthPadding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            builder: (context, padding) => ListView.builder(
              padding: padding,
              itemCount: paragraphs.length,
              itemBuilder: (context, index) => switch (paragraphs[index]) {
                null => const Divider(height: 32),
                final paragraph => _Paragraph(paragraph),
              },
            ),
          );
        },
      ),
    );
  }
}

class _Paragraph extends StatelessWidget {
  const _Paragraph(this.paragraph);

  final LicenseParagraph paragraph;

  @override
  Widget build(BuildContext context) {
    final centered = paragraph.indent == LicenseParagraph.centeredIndent;
    return Padding(
      padding: EdgeInsetsDirectional.only(
        top: 8,
        start: centered ? 0 : 16.0 * paragraph.indent,
      ),
      child: Text(
        paragraph.text,
        textAlign: centered ? TextAlign.center : TextAlign.start,
        style: centered ? const TextStyle(fontWeight: FontWeight.bold) : null,
      ),
    );
  }
}
