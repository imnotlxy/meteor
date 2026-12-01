//! Takes the strings notifications are worded with out of the app's own
//! translations (`lib/l10n/*.arb`), so that every process that words a
//! notification says what the app says. This is the one place that reads
//! them: [`LANGUAGES`] names each file.

use std::{env, fmt::Write as _, fs, path::Path};

/// The constant each language's strings are generated as, and its file.
const LANGUAGES: [(&str, &str); 2] = [
    ("ENGLISH", "app_en.arb"),
    ("SIMPLIFIED_CHINESE", "app_zh.arb"),
];

/// What a notification can say: the names of the strings, or what they
/// start with.
const WORDED: [&str; 9] = [
    "notificationNewMessage",
    "notificationMentionBody",
    "notificationSenderBody",
    "notificationGenericBody",
    "messagePreview",
    "messageEmote",
    "messageCustomEmoji",
    "roomEvent",
    "roomTileInvitedYou",
];

fn main() {
    let manifest = env::var("CARGO_MANIFEST_DIR").unwrap_or_default();
    let translations = Path::new(&manifest).join("../../lib/l10n");
    let mut generated = String::new();
    for (constant, file) in LANGUAGES {
        let path = translations.join(file);
        println!("cargo:rerun-if-changed={}", path.display());
        let source = match fs::read_to_string(&path) {
            Ok(source) => source,
            Err(error) => panic!("reading {}: {error}", path.display()),
        };
        let entries: serde_json::Map<String, serde_json::Value> =
            match serde_json::from_str(&source) {
                Ok(entries) => entries,
                Err(error) => panic!("parsing {}: {error}", path.display()),
            };
        let _ = writeln!(
            generated,
            "pub(super) const {constant}: &[(&str, &str)] = &["
        );
        for (name, value) in &entries {
            let worded = WORDED.iter().any(|prefix| name.starts_with(prefix));
            if let (true, Some(text)) = (worded, value.as_str()) {
                let _ = writeln!(generated, "    ({name:?}, {text:?}),");
            }
        }
        generated.push_str("];\n");
    }
    let out = env::var("OUT_DIR").unwrap_or_default();
    let written = fs::write(Path::new(&out).join("notification_strings.rs"), generated);
    if let Err(error) = written {
        panic!("writing the notification strings: {error}");
    }
}
