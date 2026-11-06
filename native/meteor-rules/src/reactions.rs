//! Shortcodes of MSC4027 custom image reactions.

/// The field of a reaction's content holding the shortcode.
pub const SHORTCODE_FIELD: &str = "com.beeper.reaction.shortcode";

pub fn is_image_reaction_key(key: &str) -> bool {
    key.starts_with("mxc://")
}

/// The shortcode as sent on the wire, wrapped in colons like other clients do.
pub fn wire_shortcode(shortcode: &str) -> Option<String> {
    let name = shortcode.trim().trim_matches(':').trim();
    (!name.is_empty()).then(|| format!(":{name}:"))
}

/// The shortcode in the `content` of a reaction event.
pub fn shortcode_from_reaction_content(content: &serde_json::Value) -> Option<String> {
    content
        .get(SHORTCODE_FIELD)?
        .as_str()
        .map(str::trim)
        .filter(|shortcode| !shortcode.is_empty())
        .map(str::to_owned)
}

#[cfg(test)]
mod tests {
    use super::{
        SHORTCODE_FIELD, is_image_reaction_key, shortcode_from_reaction_content, wire_shortcode,
    };
    use serde_json::json;

    #[test]
    fn only_mxc_keys_are_image_reactions() {
        assert!(is_image_reaction_key("mxc://localhost/party"));
        assert!(!is_image_reaction_key("👍"));
    }

    #[test]
    fn shortcodes_go_out_wrapped_in_colons() {
        assert_eq!(wire_shortcode(" party ").as_deref(), Some(":party:"));
        assert_eq!(wire_shortcode(":party:").as_deref(), Some(":party:"));
        assert_eq!(wire_shortcode(" :: "), None);
    }

    #[test]
    fn shortcodes_are_read_trimmed_and_only_as_text() {
        let read = |value| shortcode_from_reaction_content(&json!({ SHORTCODE_FIELD: value }));
        assert_eq!(read(json!(" :party: ")).as_deref(), Some(":party:"));
        assert_eq!(read(json!("  ")), None);
        assert_eq!(read(json!(7)), None);
        assert_eq!(shortcode_from_reaction_content(&json!({})), None);
    }
}
