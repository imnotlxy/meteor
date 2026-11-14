//! The previews of the web pages messages link to, which the homeserver
//! reads for the account (`GET /_matrix/client/v1/media/preview_url`): the
//! page sees the homeserver ask, never this device.
//!
//! Every answer is kept in the account's store by URL, a failed one too, so a
//! page is asked about once while its answer lasts however often messages
//! show it. Requests for one URL that come in together wait for the first. A
//! server that does not have the endpoint is not asked again for this
//! session until it says that its versions changed.

use super::locks::KeyedLocks;
use super::rooms_settings::stored_room_encryption;
use super::support::{parse_room, session_of, store_failure};
use crate::accounts::Account;
use crate::runtime::Session;
use meteor_dto::{ErrorCode, HubError, LinkPreviewAnswerData, LinkPreviewData};
use meteor_net::NetError;
use meteor_rules::link_previews::link_preview as preview_of;
use meteor_store::{LinkPreviewRow, RoomEncryption};
use ruma::{
    MilliSecondsSinceUnixEpoch, UInt,
    api::{
        SupportedVersions,
        client::authenticated_media::get_media_preview,
        error::{ErrorKind, IntoHttpError},
    },
};
use std::net::{Ipv4Addr, Ipv6Addr};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

/// Pages change, but a message shown again within a day shows what it did.
const ANSWER_LASTS: Duration = Duration::from_secs(24 * 60 * 60);
/// A page that could not be read may be back soon, but not with every
/// message that links to it.
const FAILURE_LASTS: Duration = Duration::from_secs(60 * 60);

/// What an account's previews share while its session runs.
#[derive(Default)]
pub struct LinkPreviews {
    fetches: KeyedLocks<String>,
    /// The versions the server had when it said it has no previews.
    unsupported_with: Mutex<Option<Arc<SupportedVersions>>>,
}

/// The preview of `url`, or `None` where there is none to show: the page has
/// nothing for a card, the server could not read it or has no previews, with
/// how long that answer holds. An error means the homeserver could not be
/// reached, and that asking again later may bring one, or that the message
/// in `room_id` may not have the homeserver read the page: links in an
/// encrypted room only when `in_encrypted_rooms`, and in a room whose
/// encryption is not known yet not at all.
pub async fn link_preview(
    account: &Arc<Account>,
    room_id: &str,
    url: &str,
    in_encrypted_rooms: bool,
) -> Result<LinkPreviewAnswerData, HubError> {
    let session = session_of(account)?;
    let url = web_address(url)?;
    let room_id = parse_room(room_id)?;
    match stored_room_encryption(&session, &room_id).await? {
        RoomEncryption::NotEncrypted => {}
        RoomEncryption::Encrypted if in_encrypted_rooms => {}
        RoomEncryption::Encrypted => {
            return Err(HubError::new(
                ErrorCode::Forbidden,
                "Link previews are off in encrypted rooms",
            ));
        }
        RoomEncryption::Unknown => {
            return Err(HubError::new(
                ErrorCode::Forbidden,
                "The room's encryption is not known yet",
            ));
        }
    }
    let now = MilliSecondsSinceUnixEpoch::now();
    if let Some(row) = fresh_row(&session, &url, now).await? {
        return Ok(answer_from(&row));
    }
    let lock = session.link_previews.fetches.of(&url);
    let _fetching = lock.lock().await;
    if let Some(row) = fresh_row(&session, &url, now).await? {
        return Ok(answer_from(&row));
    }
    if is_unsupported(&session).await {
        return Ok(LinkPreviewAnswerData::default());
    }
    let request = get_media_preview::v1::Request::new(url.clone());
    let open_graph = match session.send_waiting_out_limits(request).await {
        Ok(response) => Some(
            response
                .data
                .map_or_else(|| "{}".to_owned(), |data| data.get().to_owned()),
        ),
        Err(error) if lacks_previews(&error) => {
            mark_unsupported(&session).await;
            return Ok(LinkPreviewAnswerData::default());
        }
        Err(NetError::Api(_)) => None,
        // Not kept: the homeserver did not answer, so it may soon.
        Err(error) => return Err(error.to_hub("Could not ask for a link preview")),
    };
    let row = LinkPreviewRow {
        url,
        fetched_at: MilliSecondsSinceUnixEpoch::now(),
        open_graph,
    };
    let answer = answer_from(&row);
    let forgotten = before(row.fetched_at, ANSWER_LASTS);
    session
        .store
        .write_replayable(move |tx| {
            tx.put_link_preview(&row)?;
            tx.remove_link_previews_before(forgotten)
        })
        .await
        .map_err(store_failure)?;
    Ok(answer)
}

/// Only pages on the web have previews, and only those the homeserver may
/// be asked about: not with the credentials of whoever sent the link, and
/// not on the homeserver's own machine or the network it is in.
fn web_address(url: &str) -> Result<String, HubError> {
    let parsed = url::Url::parse(url.trim())
        .map_err(|error| HubError::invalid(format!("Invalid link: {error}")))?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return Err(HubError::invalid("Only web pages have previews"));
    }
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(HubError::invalid("Links with credentials have no previews"));
    }
    match parsed.host() {
        Some(host) if is_public_host(&host) => Ok(url.trim().to_owned()),
        Some(_) => Err(HubError::invalid("Local addresses have no previews")),
        None => Err(HubError::invalid("Only web pages have previews")),
    }
}

/// Whether `host` names a machine out on the web, as far as the address
/// itself tells: a name could still lead anywhere, which the homeserver's
/// own rules for previews have to stop.
fn is_public_host(host: &url::Host<&str>) -> bool {
    match host {
        url::Host::Domain(name) => {
            let name = name.trim_end_matches('.').to_ascii_lowercase();
            name != "localhost" && !name.ends_with(".localhost")
        }
        url::Host::Ipv4(address) => is_public_ipv4(*address),
        url::Host::Ipv6(address) => is_public_ipv6(*address),
    }
}

fn is_public_ipv4(address: Ipv4Addr) -> bool {
    let [first, second, ..] = address.octets();
    let shared = first == 100 && (64..128).contains(&second);
    !(address.is_unspecified()
        || first == 0
        || address.is_loopback()
        || address.is_private()
        || address.is_link_local()
        || shared
        || address.is_broadcast())
}

fn is_public_ipv6(address: Ipv6Addr) -> bool {
    if let Some(mapped) = address.to_ipv4_mapped() {
        return is_public_ipv4(mapped);
    }
    let first = address.segments()[0];
    let unique_local = first & 0xfe00 == 0xfc00;
    let link_local = first & 0xffc0 == 0xfe80;
    let site_local = first & 0xffc0 == 0xfec0;
    !(address.is_unspecified() || address.is_loopback() || unique_local || link_local || site_local)
}

async fn fresh_row(
    session: &Session,
    url: &str,
    now: MilliSecondsSinceUnixEpoch,
) -> Result<Option<LinkPreviewRow>, HubError> {
    let key = url.to_owned();
    let row = session
        .store
        .read(move |tx| tx.link_preview(&key))
        .await
        .map_err(store_failure)?;
    Ok(row.filter(|row| {
        let lasts = match row.open_graph {
            Some(_) => ANSWER_LASTS,
            None => FAILURE_LASTS,
        };
        row.fetched_at >= before(now, lasts)
    }))
}

fn answer_from(row: &LinkPreviewRow) -> LinkPreviewAnswerData {
    let lasts = match row.open_graph {
        Some(_) => ANSWER_LASTS,
        None => FAILURE_LASTS,
    };
    let span = UInt::try_from(lasts.as_millis()).unwrap_or(UInt::MAX);
    LinkPreviewAnswerData {
        preview: preview_from(row),
        fresh_until: Some(row.fetched_at.0.saturating_add(span).into()),
    }
}

fn preview_from(row: &LinkPreviewRow) -> Option<LinkPreviewData> {
    let open_graph = serde_json::from_str(row.open_graph.as_deref()?).ok()?;
    preview_of(&row.url, &open_graph)
}

fn before(time: MilliSecondsSinceUnixEpoch, span: Duration) -> MilliSecondsSinceUnixEpoch {
    let span = UInt::try_from(span.as_millis()).unwrap_or(UInt::MAX);
    MilliSecondsSinceUnixEpoch(time.0.saturating_sub(span))
}

/// The server's answer that it has no such endpoint, as opposed to one
/// about the page: an unknown request, or a 404 that is no Matrix error.
fn lacks_previews(error: &NetError) -> bool {
    match error {
        NetError::Api(_) => match error.api_kind() {
            Some(ErrorKind::Unrecognized) => true,
            Some(_) => false,
            None => error.status().is_some_and(|status| status.as_u16() == 404),
        },
        NetError::Request(error) => matches!(
            **error,
            IntoHttpError::NoUnstablePath | IntoHttpError::EndpointRemoved(_)
        ),
        _ => false,
    }
}

async fn mark_unsupported(session: &Session) {
    let versions = session.net.supported_versions().await.ok();
    *unsupported_with(session) = versions;
}

/// Whether the server said it has no previews and still has the versions it
/// had then. A server that cannot be asked about its versions now is taken
/// to have them still.
async fn is_unsupported(session: &Session) -> bool {
    let Some(then) = unsupported_with(session).clone() else {
        return false;
    };
    let Ok(now) = session.net.supported_versions().await else {
        return true;
    };
    let unchanged = now.versions == then.versions && now.features == then.features;
    if !unchanged {
        *unsupported_with(session) = None;
    }
    unchanged
}

fn unsupported_with(
    session: &Session,
) -> std::sync::MutexGuard<'_, Option<Arc<SupportedVersions>>> {
    session
        .link_previews
        .unsupported_with
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
}

#[cfg(test)]
#[path = "link_previews_tests.rs"]
mod tests;
