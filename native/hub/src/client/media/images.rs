//! Matrix media downloads and local attachment persistence.

use super::outgoing_image::decodes;
use crate::client::rooms::lookup::known_room;
use crate::client::session::lifecycle::{current_client, record_account_avatar};
use crate::error::{ErrorCode, HubError, HubResult, categorize};
use matrix_sdk::{
    Client,
    media::{Media, MediaFormat, MediaRequestParameters, MediaThumbnailSettings},
    ruma::events::room::MediaSource,
};
use std::{sync::Arc, time::Duration};
use tokio::{task::spawn_blocking, time::timeout};

const MESSAGE_IMAGE_DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(20);
/// The gallery asks for originals directly, which can be many megabytes; they
/// get the same budget as audio rather than the per-step thumbnail one.
const MESSAGE_ORIGINAL_IMAGE_DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(60);

pub async fn get_room_avatar(
    room_id: &str,
    avatar_url: &str,
    width: u32,
    height: u32,
) -> HubResult<Option<Vec<u8>>> {
    let client = current_client().await?;
    known_room(&client, room_id)?;

    get_avatar_media(&client, avatar_url, width, height, false).await
}

pub async fn get_account_avatar(
    avatar_url: &str,
    width: u32,
    height: u32,
) -> HubResult<Option<Vec<u8>>> {
    let client = current_client().await?;
    let avatar = get_avatar_media(&client, avatar_url, width, height, false).await?;
    if let Some(bytes) = &avatar {
        record_account_avatar(avatar_url.to_owned(), bytes.clone()).await;
    }
    Ok(avatar)
}

/// Inline images such as custom emoticons are addressed only by their mxc URI.
/// `original` skips the thumbnail so animated images keep their frames.
/// `refetch` drops stored copies first, for when the last one did not decode.
pub async fn get_mxc_image(
    url: &str,
    width: u32,
    height: u32,
    original: bool,
    refetch: bool,
) -> HubResult<Option<Vec<u8>>> {
    let client = current_client().await?;
    if !original {
        return get_avatar_media(&client, url, width, height, refetch).await;
    }
    if url.is_empty() {
        return Ok(None);
    }

    let request = MediaRequestParameters {
        source: MediaSource::Plain(matrix_sdk::ruma::OwnedMxcUri::from(url.to_owned())),
        format: MediaFormat::File,
    };
    let media = client.media();
    if refetch {
        drop_stored_copy(&media, &request).await?;
    }
    match timeout(
        MESSAGE_IMAGE_DOWNLOAD_TIMEOUT,
        media.get_media_content(&request, true),
    )
    .await
    {
        Ok(Ok(bytes)) => Ok(Some(bytes)),
        Ok(Err(error)) => Err(HubError::sdk("Failed to load image", &error)),
        Err(error) => Err(HubError::sdk("Failed to load image", &error)),
    }
}

async fn get_avatar_media(
    client: &Client,
    avatar_url: &str,
    width: u32,
    height: u32,
    refetch: bool,
) -> HubResult<Option<Vec<u8>>> {
    if avatar_url.is_empty() {
        return Ok(None);
    }

    let thumbnail_settings = MediaThumbnailSettings::new(width.max(1).into(), height.max(1).into());
    let source = MediaSource::Plain(matrix_sdk::ruma::OwnedMxcUri::from(avatar_url.to_owned()));
    let thumbnail_request = MediaRequestParameters {
        source: source.clone(),
        format: MediaFormat::Thumbnail(thumbnail_settings),
    };
    let media = client.media();
    let file_request = MediaRequestParameters {
        source,
        format: MediaFormat::File,
    };
    if refetch {
        drop_stored_copy(&media, &thumbnail_request).await?;
        drop_stored_copy(&media, &file_request).await?;
    }

    match media.get_media_content(&thumbnail_request, true).await {
        Ok(bytes) => Ok(Some(bytes)),
        Err(thumbnail_error) => {

            media
                .get_media_content(&file_request, true)
                .await
                .map(Some)
                .map_err(|file_error| {
                    HubError::sdk(
                        &format!(
                            "Failed to load avatar thumbnail: {thumbnail_error}; failed to load original avatar"
                        ),
                        &file_error,
                    )
                })
        }
    }
}

/// The SDK serves media from its store before asking the server, so a copy
/// that did not decode keeps coming back until it is dropped.
async fn drop_stored_copy(media: &Media, request: &MediaRequestParameters) -> HubResult<()> {
    media
        .remove_media_content(request)
        .await
        .map_err(|error| HubError::sdk("Failed to drop the stored image", &error))
}

/// Which copy of a message image to fetch.
#[derive(Clone, Copy, Debug)]
pub struct MessageImageFormat {
    pub width: u32,
    pub height: u32,
    /// Skips thumbnails altogether.
    pub original: bool,
    /// Asks the server for an animated thumbnail (MSC2705) for a timeline
    /// item that may move but is too large, or of unknown size, to download
    /// whole without a tap. It never falls back to the original: servers
    /// without support answer with a still thumbnail, and encrypted media,
    /// which the server cannot thumbnail, gets only the still thumbnail its
    /// sender attached, if any.
    pub animated: bool,
}

const ATTACHED_THUMBNAIL: &str = "event thumbnail";

/// The copies to try in turn, best first.
fn message_image_requests(
    source: MediaSource,
    thumbnail_source: Option<MediaSource>,
    format: MessageImageFormat,
) -> Vec<(&'static str, MediaRequestParameters)> {
    let MessageImageFormat {
        width,
        height,
        original,
        animated,
    } = format;
    if original {
        return vec![(
            "original image",
            MediaRequestParameters {
                source,
                format: MediaFormat::File,
            },
        )];
    }
    let is_encrypted = matches!(source, MediaSource::Encrypted(_));
    let mut thumbnail_settings =
        MediaThumbnailSettings::new(width.max(1).into(), height.max(1).into());
    thumbnail_settings.animated = animated;
    // The SDK answers a thumbnail request for encrypted media with the
    // whole original, which an autoplay request must never download.
    let generated = (!animated || !is_encrypted).then(|| {
        (
            "generated thumbnail",
            MediaRequestParameters {
                source: source.clone(),
                format: MediaFormat::Thumbnail(thumbnail_settings),
            },
        )
    });
    let attached = thumbnail_source.map(|source| {
        (
            ATTACHED_THUMBNAIL,
            MediaRequestParameters {
                source,
                format: MediaFormat::File,
            },
        )
    });
    let whole = (!animated).then(|| {
        (
            "original image",
            MediaRequestParameters {
                source,
                format: MediaFormat::File,
            },
        )
    });
    // For a still image the sender's thumbnail comes first: for encrypted
    // media the generated request would fetch the whole file, and servers
    // ignore the EXIF orientation of an original sent as it is. Only a
    // server can keep the frames of an animation.
    let thumbnails = if animated {
        [generated, attached]
    } else {
        [attached, generated]
    };
    thumbnails.into_iter().chain([whole]).flatten().collect()
}

/// `Ok(None)` when no copy may be fetched, such as an autoplay request for
/// encrypted media without an attached thumbnail.
pub async fn get_message_image(
    room_id: &str,
    image_source: &str,
    image_thumbnail_source: Option<&str>,
    format: MessageImageFormat,
    refetch: bool,
) -> HubResult<Option<Vec<u8>>> {
    let client = current_client().await?;
    known_room(&client, room_id)?;

    let source = serde_json::from_str::<MediaSource>(image_source)
        .map_err(|error| HubError::invalid(format!("Invalid image source: {error}")))?;
    let thumbnail_source = image_thumbnail_source
        .map(serde_json::from_str::<MediaSource>)
        .transpose()
        .map_err(|error| HubError::invalid(format!("Invalid image thumbnail source: {error}")))?;
    let media = client.media();
    let original = format.original;
    let requests = message_image_requests(source, thumbnail_source, format);
    if requests.is_empty() {
        return Ok(None);
    }
    first_usable_copy(&media, requests, original, refetch)
        .await
        .map(Some)
}

/// What a sender attached is only as good as that sender, and a broken
/// thumbnail would hide an original that is fine, so it has to decode before
/// it stands in for what comes after it.
async fn is_usable(label: &str, is_last: bool, bytes: &Arc<Vec<u8>>) -> bool {
    if label != ATTACHED_THUMBNAIL || is_last {
        return true;
    }
    let bytes = Arc::clone(bytes);
    spawn_blocking(move || decodes(&bytes))
        .await
        .unwrap_or(false)
}

pub(super) async fn first_usable_copy(
    media: &Media,
    requests: Vec<(&'static str, MediaRequestParameters)>,
    original: bool,
    refetch: bool,
) -> HubResult<Vec<u8>> {
    let mut errors = Vec::new();
    let mut code = ErrorCode::Unknown;
    let last = requests.len() - 1;

    for (index, (label, request)) in requests.into_iter().enumerate() {
        if refetch {
            drop_stored_copy(media, &request).await?;
        }
        let download_timeout = if original {
            MESSAGE_ORIGINAL_IMAGE_DOWNLOAD_TIMEOUT
        } else {
            MESSAGE_IMAGE_DOWNLOAD_TIMEOUT
        };
        match timeout(download_timeout, media.get_media_content(&request, true)).await {
            Ok(Ok(bytes)) => {
                let bytes = Arc::new(bytes);
                if is_usable(label, index == last, &bytes).await {
                    return Ok(Arc::unwrap_or_clone(bytes));
                }
                code = ErrorCode::Invalid;
                errors.push(format!("{label}: does not decode"));
            }
            Ok(Err(error)) => {
                code = categorize(&error);
                errors.push(format!("{label}: {error}"));
            }
            Err(_) => {
                code = ErrorCode::Timeout;
                errors.push(format!("{label}: timed out"));
            }
        }
    }

    // The last attempt was the most complete copy, so its failure says most.
    Err(HubError::new(
        code,
        format!("Failed to load image: {}", errors.join("; ")),
    ))
}

#[cfg(test)]
mod tests {
    use super::{MessageImageFormat, message_image_requests};
    use matrix_sdk::{
        media::MediaFormat,
        ruma::{events::room::MediaSource, owned_mxc_uri},
    };

    fn encrypted(url: &str) -> MediaSource {
        serde_json::from_value(serde_json::json!({
            "file": {
                "url": url,
                "key": {
                    "kty": "oct",
                    "key_ops": ["encrypt", "decrypt"],
                    "alg": "A256CTR",
                    "k": "qcHVMSgYg-71CauWBezXI5qkaRb0LuIy-Wx5kIaHMIA",
                    "ext": true,
                },
                "iv": "X85+XgHN+HEAAAAAAAAAAA",
                "hashes": { "sha256": "5qG4fFnbbVdlAW4Rpyt9P3AYyrb5DOR3/+tVHT3HJ0w" },
                "v": "v2",
            },
        }))
        .unwrap_or_else(|error| panic!("the source should parse: {error}"))
    }

    fn url(source: &MediaSource) -> &str {
        match source {
            MediaSource::Plain(uri) => uri.as_str(),
            MediaSource::Encrypted(file) => file.url.as_str(),
        }
    }

    fn format(original: bool, animated: bool) -> MessageImageFormat {
        MessageImageFormat {
            width: 320,
            height: 240,
            original,
            animated,
        }
    }

    /// Whether any request may download the whole of `source`.
    fn fetches_whole(
        requests: &[(&str, matrix_sdk::media::MediaRequestParameters)],
        source: &MediaSource,
    ) -> bool {
        requests.iter().any(|(_, request)| {
            url(&request.source) == url(source)
                && (matches!(request.format, MediaFormat::File)
                    || matches!(request.source, MediaSource::Encrypted(_)))
        })
    }

    #[test]
    fn a_still_thumbnail_falls_back_to_the_original() {
        let source = MediaSource::Plain(owned_mxc_uri!("mxc://localhost/still"));
        let requests = message_image_requests(source.clone(), None, format(false, false));
        assert_eq!(
            requests.iter().map(|(label, _)| *label).collect::<Vec<_>>(),
            ["generated thumbnail", "original image"]
        );
        assert!(fetches_whole(&requests, &source));
    }

    #[test]
    fn encrypted_media_tries_its_attached_thumbnail_before_the_whole_file() {
        let source = encrypted("mxc://localhost/photo");
        let attached = encrypted("mxc://localhost/thumb");
        let requests = message_image_requests(source, Some(attached), format(false, false));

        assert_eq!(
            requests.iter().map(|(label, _)| *label).collect::<Vec<_>>(),
            ["event thumbnail", "generated thumbnail", "original image"]
        );
    }

    #[test]
    fn a_still_image_prefers_the_thumbnail_its_sender_attached() {
        let source = MediaSource::Plain(owned_mxc_uri!("mxc://localhost/photo"));
        let attached = MediaSource::Plain(owned_mxc_uri!("mxc://localhost/thumb"));
        let requests = message_image_requests(source, Some(attached), format(false, false));

        assert_eq!(
            requests.iter().map(|(label, _)| *label).collect::<Vec<_>>(),
            ["event thumbnail", "generated thumbnail", "original image"]
        );
    }

    #[test]
    fn an_animated_thumbnail_never_falls_back_to_the_original() {
        let source = MediaSource::Plain(owned_mxc_uri!("mxc://localhost/gif"));
        let attached = MediaSource::Plain(owned_mxc_uri!("mxc://localhost/thumb"));
        let requests = message_image_requests(source.clone(), Some(attached), format(false, true));

        assert_eq!(
            requests.iter().map(|(label, _)| *label).collect::<Vec<_>>(),
            ["generated thumbnail", "event thumbnail"]
        );
        assert!(!fetches_whole(&requests, &source));
        let MediaFormat::Thumbnail(settings) = &requests[0].1.format else {
            panic!("the first request should be a thumbnail");
        };
        assert!(settings.animated);
    }

    #[test]
    fn encrypted_autoplay_uses_only_the_attached_thumbnail() {
        let source = encrypted("mxc://localhost/gif");
        let attached = encrypted("mxc://localhost/thumb");
        let requests =
            message_image_requests(source.clone(), Some(attached.clone()), format(false, true));

        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].0, "event thumbnail");
        assert_eq!(url(&requests[0].1.source), url(&attached));
        assert!(!fetches_whole(&requests, &source));

        assert!(message_image_requests(source, None, format(false, true)).is_empty());
    }

    #[test]
    fn an_original_skips_thumbnails() {
        let source = encrypted("mxc://localhost/gif");
        let attached = encrypted("mxc://localhost/thumb");
        let requests = message_image_requests(source.clone(), Some(attached), format(true, false));
        assert_eq!(requests.len(), 1);
        assert_eq!(url(&requests[0].1.source), url(&source));
    }
}
