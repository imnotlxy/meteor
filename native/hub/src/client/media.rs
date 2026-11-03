//! Matrix media downloads and local attachment persistence.

use super::room_lookup::known_room;
use super::session::current_client;
use crate::error::{ErrorCode, HubError, HubResult, categorize};
use matrix_sdk::{
    Client,
    media::{Media, MediaFormat, MediaRequestParameters, MediaThumbnailSettings},
    ruma::events::room::MediaSource,
};
use std::time::Duration;
use tokio::time::timeout;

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
    get_avatar_media(&client, avatar_url, width, height, false).await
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

pub async fn get_message_image(
    room_id: &str,
    image_source: &str,
    image_thumbnail_source: Option<&str>,
    width: u32,
    height: u32,
    original: bool,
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
    let thumbnail_settings = MediaThumbnailSettings::new(width.max(1).into(), height.max(1).into());
    let media = client.media();

    let requests = [
        (!original).then(|| {
            (
                "generated thumbnail",
                MediaRequestParameters {
                    source: source.clone(),
                    format: MediaFormat::Thumbnail(thumbnail_settings),
                },
            )
        }),
        thumbnail_source.filter(|_| !original).map(|source| {
            (
                "event thumbnail",
                MediaRequestParameters {
                    source,
                    format: MediaFormat::File,
                },
            )
        }),
        Some((
            "original image",
            MediaRequestParameters {
                source,
                format: MediaFormat::File,
            },
        )),
    ];
    let mut errors = Vec::new();
    let mut code = ErrorCode::Unknown;

    for (label, request) in requests.into_iter().flatten() {
        if refetch {
            drop_stored_copy(&media, &request).await?;
        }
        let download_timeout = if original {
            MESSAGE_ORIGINAL_IMAGE_DOWNLOAD_TIMEOUT
        } else {
            MESSAGE_IMAGE_DOWNLOAD_TIMEOUT
        };
        match timeout(download_timeout, media.get_media_content(&request, true)).await {
            Ok(Ok(bytes)) => return Ok(Some(bytes)),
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

    // The original image was the last attempt, so its failure says most.
    Err(HubError::new(
        code,
        format!("Failed to load image: {}", errors.join("; ")),
    ))
}
