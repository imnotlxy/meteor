//! Matrix media downloads and local attachment persistence.

use super::session::current_client;
use crate::error::{HubError, HubResult};
use matrix_sdk::{
    Client,
    media::{MediaFormat, MediaRequestParameters, MediaThumbnailSettings},
    ruma::events::room::MediaSource,
};
use std::{path::Path, time::Duration};
use tokio::time::timeout;

const MESSAGE_IMAGE_DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(20);
/// The gallery asks for originals directly, which can be many megabytes; they
/// get the same budget as audio rather than the per-step thumbnail one.
const MESSAGE_ORIGINAL_IMAGE_DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(60);
const MESSAGE_AUDIO_DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(60);

pub async fn get_room_avatar(
    room_id: &str,
    avatar_url: &str,
    width: u32,
    height: u32,
) -> HubResult<Option<Vec<u8>>> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    get_avatar_media(&client, avatar_url, width, height).await
}

pub async fn get_account_avatar(
    avatar_url: &str,
    width: u32,
    height: u32,
) -> HubResult<Option<Vec<u8>>> {
    let client = current_client().await?;
    get_avatar_media(&client, avatar_url, width, height).await
}

/// Inline images such as custom emoticons are addressed only by their mxc URI.
/// `original` skips the thumbnail so animated images keep their frames.
pub async fn get_mxc_image(
    url: &str,
    width: u32,
    height: u32,
    original: bool,
) -> HubResult<Option<Vec<u8>>> {
    let client = current_client().await?;
    if !original {
        return get_avatar_media(&client, url, width, height).await;
    }
    if url.is_empty() {
        return Ok(None);
    }

    let request = MediaRequestParameters {
        source: MediaSource::Plain(matrix_sdk::ruma::OwnedMxcUri::from(url.to_owned())),
        format: MediaFormat::File,
    };
    match timeout(
        MESSAGE_IMAGE_DOWNLOAD_TIMEOUT,
        client.media().get_media_content(&request, true),
    )
    .await
    {
        Ok(Ok(bytes)) => Ok(Some(bytes)),
        Ok(Err(error)) => Err(format!("Failed to load image: {error}").into()),
        Err(_) => Err("Failed to load image: timed out".into()),
    }
}

async fn get_avatar_media(
    client: &Client,
    avatar_url: &str,
    width: u32,
    height: u32,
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

    match media.get_media_content(&thumbnail_request, true).await {
        Ok(bytes) => Ok(Some(bytes)),
        Err(thumbnail_error) => {
            let file_request = MediaRequestParameters {
                source,
                format: MediaFormat::File,
            };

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

pub async fn get_message_image(
    room_id: &str,
    image_source: &str,
    image_thumbnail_source: Option<&str>,
    width: u32,
    height: u32,
    original: bool,
) -> HubResult<Option<Vec<u8>>> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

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

    for (label, request) in requests.into_iter().flatten() {
        let download_timeout = if original {
            MESSAGE_ORIGINAL_IMAGE_DOWNLOAD_TIMEOUT
        } else {
            MESSAGE_IMAGE_DOWNLOAD_TIMEOUT
        };
        match timeout(download_timeout, media.get_media_content(&request, true)).await {
            Ok(Ok(bytes)) => return Ok(Some(bytes)),
            Ok(Err(error)) => errors.push(format!("{label}: {error}")),
            Err(_) => errors.push(format!("{label}: timed out")),
        }
    }

    Err(format!("Failed to load image: {}", errors.join("; ")).into())
}

pub async fn save_message_file(
    room_id: &str,
    file_source: &str,
    destination_path: &str,
    file_name: String,
    mime_type: &str,
) -> HubResult<()> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    let source = serde_json::from_str::<MediaSource>(file_source)
        .map_err(|error| HubError::invalid(format!("Invalid file source: {error}")))?;
    let request = MediaRequestParameters {
        source,
        format: MediaFormat::File,
    };
    let destination = Path::new(destination_path);
    let parent = destination
        .parent()
        .ok_or_else(|| "Invalid save location".to_string())?;
    std::fs::create_dir_all(parent)
        .map_err(|error| HubError::sdk("Failed to prepare save location", &error))?;
    let parsed_mime_type = mime_type.parse().unwrap_or(mime::APPLICATION_OCTET_STREAM);
    let media_file = client
        .media()
        .get_media_file(
            &request,
            Some(file_name),
            &parsed_mime_type,
            false,
            Some(parent.to_string_lossy().into_owned()),
        )
        .await
        .map_err(|error| HubError::sdk("Failed to download file", &error))?;

    media_file
        .persist(destination)
        .map(|_| ())
        .map_err(|error| HubError::sdk("Failed to save file", &error.error))
}

pub async fn get_message_audio(room_id: &str, audio_source: &str) -> HubResult<Option<Vec<u8>>> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    let source = serde_json::from_str::<MediaSource>(audio_source)
        .map_err(|error| HubError::invalid(format!("Invalid audio source: {error}")))?;
    let request = MediaRequestParameters {
        source,
        format: MediaFormat::File,
    };

    match timeout(
        MESSAGE_AUDIO_DOWNLOAD_TIMEOUT,
        client.media().get_media_content(&request, true),
    )
    .await
    {
        Ok(Ok(bytes)) => Ok(Some(bytes)),
        Ok(Err(error)) => Err(format!("Failed to load audio: {error}").into()),
        Err(_) => Err("Failed to load audio: timed out".into()),
    }
}
