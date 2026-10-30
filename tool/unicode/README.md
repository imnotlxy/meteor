# Unicode and CLDR emoji data

Inputs of `tool/generate_emoji_data.dart`, kept unmodified as downloaded.

| File | Version | Source |
| --- | --- | --- |
| `emoji-data.txt` | Unicode 18.0.0 | https://www.unicode.org/Public/18.0.0/ucd/emoji/emoji-data.txt |
| `emoji-variation-sequences.txt` | Unicode 18.0.0 | https://www.unicode.org/Public/18.0.0/ucd/emoji/emoji-variation-sequences.txt |
| `emoji-test.txt` | Emoji 18.0 | https://www.unicode.org/Public/18.0.0/emoji/emoji-test.txt |
| `cldr/annotations-en.json` | CLDR 49.0.0 | https://raw.githubusercontent.com/unicode-org/cldr-json/49.0.0/cldr-json/cldr-annotations-full/annotations/en/annotations.json |
| `cldr/annotations-zh.json` | CLDR 49.0.0 | https://raw.githubusercontent.com/unicode-org/cldr-json/49.0.0/cldr-json/cldr-annotations-full/annotations/zh/annotations.json |
| `cldr/annotationsDerived-en.json` | CLDR 49.0.0 | https://raw.githubusercontent.com/unicode-org/cldr-json/49.0.0/cldr-json/cldr-annotations-derived-full/annotationsDerived/en/annotations.json |
| `cldr/annotationsDerived-zh.json` | CLDR 49.0.0 | https://raw.githubusercontent.com/unicode-org/cldr-json/49.0.0/cldr-json/cldr-annotations-derived-full/annotationsDerived/zh/annotations.json |

The picker leaves out the Flags group and emoji newer than
`maxPickerEmojiVersion` in the generator, by the `E<version>` comments of
`emoji-test.txt`; both stay recognized for users to add as their own emoji.
Raise the constant once fonts on the supported platforms draw the newer emoji.

The three Unicode files must have the same version. Use the CLDR release
that supports that emoji version, and update `_cldrVersion` in the generator
to match: the CLDR JSON files do not name their release. The generator fails
if an emoji lacks a CLDR annotation.

To update, download the new files to the same names, then run from the
repository root:

```sh
dart run tool/generate_emoji_data.dart
dart format lib/unicode
```

Data © Unicode, Inc., under the [Unicode License v3](https://www.unicode.org/terms_of_use.html).
