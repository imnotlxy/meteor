//! What creating a room and creating a space read from the user's input the
//! same way: the alias, the directory listing and the preset, and the avatar
//! type, which changing a room or account avatar reads the same way too.

use crate::error::{HubError, HubResult};
use matrix_sdk::ruma::api::client::room::{Visibility, create_room::v3::RoomPreset};

/// The localpart of an alias typed as `name`, `#name` or `#name:server`.
pub(in crate::client) fn normalize_alias_localpart(alias: &str) -> Option<String> {
    let localpart = alias
        .trim()
        .trim_start_matches('#')
        .split(':')
        .next()
        .unwrap_or_default()
        .trim();
    (!localpart.is_empty()).then(|| localpart.to_owned())
}

pub(in crate::client) fn directory_visibility(published: bool) -> Visibility {
    if published {
        Visibility::Public
    } else {
        Visibility::Private
    }
}

pub(in crate::client) fn room_preset(is_public: bool) -> RoomPreset {
    if is_public {
        RoomPreset::PublicChat
    } else {
        RoomPreset::PrivateChat
    }
}

/// An avatar handed over without a type is taken for a JPEG.
pub(in crate::client) fn avatar_mime(content_type: Option<&str>) -> HubResult<mime::Mime> {
    content_type
        .unwrap_or("image/jpeg")
        .parse::<mime::Mime>()
        .map_err(|error| HubError::invalid(format!("Invalid avatar content type: {error}")))
}

#[cfg(test)]
mod tests {
    use super::{avatar_mime, normalize_alias_localpart};

    #[test]
    fn alias_localpart_accepts_full_addresses() {
        assert_eq!(
            normalize_alias_localpart("#book-club:localhost"),
            Some("book-club".to_owned())
        );
        assert_eq!(
            normalize_alias_localpart(" book-club "),
            Some("book-club".to_owned())
        );
        assert_eq!(normalize_alias_localpart("#"), None);
        assert_eq!(normalize_alias_localpart("  "), None);
    }

    #[test]
    fn an_avatar_without_a_type_is_taken_for_a_jpeg() {
        assert_eq!(avatar_mime(None).ok(), Some(mime::IMAGE_JPEG));
        assert_eq!(avatar_mime(Some("image/png")).ok(), Some(mime::IMAGE_PNG));
        assert!(avatar_mime(Some("not a type")).is_err());
    }
}
