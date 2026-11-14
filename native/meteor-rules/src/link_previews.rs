//! What a preview card shows of a web page: from the OpenGraph data the
//! homeserver's `preview_url` answers with, or from the previews the sender's
//! client bundled with the message (MSC4095), which have the same fields.

use crate::content::media_source_json;
use meteor_dto::LinkPreviewData;
use ruma::{
    OwnedMxcUri,
    events::room::{EncryptedFile, MediaSource},
};
use serde_json::Value;

/// A card shows two lines of the description at most; the rest only makes
/// every message that carries it larger.
const MAX_TITLE_CHARS: usize = 300;
const MAX_DESCRIPTION_CHARS: usize = 600;
const MAX_SITE_NAME_CHARS: usize = 100;

/// The keys of the bundled previews: the one of MSC4095 and the one Beeper
/// sends them under.
const BUNDLED_KEYS: [&str; 2] = ["m.url_previews", "com.beeper.linkpreviews"];

/// The card for `url` from what `open_graph` says about it, or `None` when it
/// says nothing a card could show.
pub fn link_preview(url: &str, open_graph: &Value) -> Option<LinkPreviewData> {
    let text = |key: &str, max_chars: usize| {
        let text = open_graph.get(key)?.as_str()?;
        let line = text.split_whitespace().collect::<Vec<_>>().join(" ");
        (!line.is_empty()).then(|| line.chars().take(max_chars).collect::<String>())
    };
    let image_source = image_source(open_graph);
    let dimension = |key: &str| {
        image_source.as_ref()?;
        let value = open_graph.get(key)?;
        let number = value
            .as_u64()
            .or_else(|| value.as_str()?.trim().parse().ok())?;
        u32::try_from(number).ok().filter(|number| *number > 0)
    };
    let preview = LinkPreviewData {
        url: url.to_owned(),
        title: text("og:title", MAX_TITLE_CHARS),
        description: text("og:description", MAX_DESCRIPTION_CHARS),
        site_name: text("og:site_name", MAX_SITE_NAME_CHARS),
        image_width: dimension("og:image:width"),
        image_height: dimension("og:image:height"),
        image_source,
    };
    let shows_something =
        preview.title.is_some() || preview.description.is_some() || preview.image_source.is_some();
    shows_something.then_some(preview)
}

/// A picture in an encrypted room is uploaded encrypted, and the key goes
/// along with the preview instead of `og:image`.
fn image_source(open_graph: &Value) -> Option<String> {
    let encrypted = open_graph
        .get("beeper:image:encryption")
        .and_then(|file| serde_json::from_value::<EncryptedFile>(file.clone()).ok())
        .filter(|file| file.url.is_valid())
        .map(|file| MediaSource::Encrypted(Box::new(file)));
    let plain = || {
        let uri = OwnedMxcUri::from(open_graph.get("og:image")?.as_str()?);
        uri.is_valid().then_some(MediaSource::Plain(uri))
    };
    media_source_json(&encrypted.or_else(plain)?)
}

/// The previews the sender bundled with a message's `content`: `None` where
/// it bundled none, and empty where it says that the message has none to
/// show, which keeps the homeserver from being asked.
pub fn bundled_link_previews(content: &Value) -> Option<Vec<LinkPreviewData>> {
    let entries = BUNDLED_KEYS
        .iter()
        .find_map(|key| content.get(key)?.as_array())?;
    Some(
        entries
            .iter()
            .filter_map(|entry| {
                let url = ["matched_url", "matrix:matched_url", "og:url"]
                    .iter()
                    .find_map(|key| entry.get(key)?.as_str())
                    .map(str::trim)
                    .filter(|url| !url.is_empty())?;
                link_preview(url, entry)
            })
            .collect(),
    )
}

#[cfg(test)]
mod tests {
    use super::{bundled_link_previews, link_preview};
    use meteor_dto::LinkPreviewData;
    use serde_json::json;

    #[test]
    fn a_page_shows_its_title_description_site_and_picture() {
        let open_graph = json!({
            "og:title": "  Rocket\n launch ",
            "og:description": "A rocket goes up.",
            "og:site_name": "Space News",
            "og:image": "mxc://localhost/picture",
            "og:image:width": 640,
            "og:image:height": "320",
            "matrix:image:size": 1024,
        });

        assert_eq!(
            link_preview("https://example.org/", &open_graph),
            Some(LinkPreviewData {
                url: "https://example.org/".to_owned(),
                title: Some("Rocket launch".to_owned()),
                description: Some("A rocket goes up.".to_owned()),
                site_name: Some("Space News".to_owned()),
                image_source: Some(r#"{"url":"mxc://localhost/picture"}"#.to_owned()),
                image_width: Some(640),
                image_height: Some(320),
            })
        );
    }

    #[test]
    fn a_page_with_nothing_to_show_has_no_card() {
        let nothing = json!({ "og:title": "   ", "og:image": "https://example.org/a.png" });

        assert_eq!(link_preview("https://example.org/", &nothing), None);
        assert_eq!(link_preview("https://example.org/", &json!(null)), None);
    }

    #[test]
    fn a_picture_without_a_valid_address_has_no_size_either() {
        let open_graph = json!({
            "og:title": "Title",
            "og:image": "not an mxc",
            "og:image:width": 10,
        });

        let preview = link_preview("https://example.org/", &open_graph);

        assert_eq!(
            preview.as_ref().and_then(|it| it.image_source.clone()),
            None
        );
        assert_eq!(preview.and_then(|it| it.image_width), None);
    }

    #[test]
    fn a_long_description_is_cut_short() {
        let open_graph = json!({ "og:description": "word ".repeat(1000) });

        let description = link_preview("https://example.org/", &open_graph)
            .and_then(|preview| preview.description)
            .unwrap_or_default();

        assert_eq!(description.chars().count(), 600);
    }

    #[test]
    fn an_encrypted_picture_keeps_its_key() {
        let file = json!({
            "url": "mxc://localhost/secret",
            "key": {
                "kty": "oct",
                "key_ops": ["encrypt", "decrypt"],
                "alg": "A256CTR",
                "k": "qcHVMSgYg-71CauWBezXI5qkaRb0LuIy-Wx5kIaHMIA",
                "ext": true
            },
            "iv": "X85+XgHN+HEAAAAAAAAAAA",
            "hashes": { "sha256": "7rOGHH9EoyJLjnz6iqEuy6dgpLw5nNsl+CJCoWqQqTY" },
            "v": "v2"
        });
        let content = json!({
            "body": "https://example.org/",
            "m.url_previews": [{
                "matched_url": "https://example.org/",
                "og:title": "Secret",
                "beeper:image:encryption": file,
            }],
        });

        let previews = bundled_link_previews(&content).unwrap_or_default();

        let source = previews
            .first()
            .and_then(|preview| preview.image_source.as_deref())
            .and_then(|source| serde_json::from_str::<serde_json::Value>(source).ok());
        assert_eq!(
            source.and_then(|source| source["file"]["url"].as_str().map(ToOwned::to_owned)),
            Some("mxc://localhost/secret".to_owned())
        );
    }

    #[test]
    fn bundled_previews_tell_none_from_an_empty_list() {
        let none = json!({ "body": "https://example.org/" });
        let empty = json!({ "body": "https://example.org/", "m.url_previews": [] });
        let beeper = json!({
            "body": "https://example.org/",
            "com.beeper.linkpreviews": [
                { "matched_url": "https://example.org/", "og:title": "Example" },
                { "og:title": "Nobody says which link" },
            ],
        });

        assert_eq!(bundled_link_previews(&none), None);
        assert_eq!(bundled_link_previews(&empty), Some(Vec::new()));
        let titles = bundled_link_previews(&beeper)
            .unwrap_or_default()
            .into_iter()
            .map(|preview| (preview.url, preview.title))
            .collect::<Vec<_>>();
        assert_eq!(
            titles,
            [(
                "https://example.org/".to_owned(),
                Some("Example".to_owned())
            )]
        );
    }
}
