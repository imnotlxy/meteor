//! Message search through the homeserver's `/search`, for rooms the server
//! can read. Unlike the local search it is not limited to the history the
//! client loaded, but some servers' full-text indexes cannot split CJK text
//! into words, so the user can turn it off.

use super::index_search::search_on_index;
use super::projection::search_result_to_chat_message;
use super::queries::{MessageSearchCriteria, MessageSearchRegistration, search_room_timeline};
use crate::client::rooms::lookup::known_room;
use crate::client::session::lifecycle::{check_issuing_session, current_client};
use crate::dto::{ChatMessageData, MessageSearchFilterData, MessageSearchPage};
use crate::error::{ErrorCode, HubError, HubResult};
use matrix_sdk::{
    Client, EncryptionState, Room,
    ruma::{
        OwnedUserId, UInt, UserId,
        api::client::{
            filter::RoomEventFilter,
            search::search_events::v3::{
                Categories, Criteria, EventContext, OrderBy, Request, ResultRoomEvents, SearchKeys,
                UserProfile,
            },
            state::get_state_event_for_key,
        },
        events::{StateEventType, room::member::RoomMemberEventContent},
    },
};
use std::collections::{BTreeMap, HashMap};

/// One page of a room message search.
pub struct MessageSearchRequest<'a> {
    pub room_id: &'a str,
    pub query: &'a str,
    pub filter: &'a MessageSearchFilterData,
    /// Continues a local search after this message.
    pub anchor_message_id: Option<&'a str>,
    pub limit: u32,
    pub search_backwards_limit: u32,
    /// Starts the search on the homeserver if the room allows it.
    pub use_server_search: bool,
    /// Searches the index of an encrypted room instead of the loaded history.
    pub use_local_index: bool,
    /// Continues a server search or a search of the index.
    pub server_next_batch: Option<&'a str>,
}

/// Runs one page of a search on the homeserver or, for what it must not or
/// cannot search, locally: a query of only filters, which `/search` cannot
/// run, and encrypted rooms, whose messages it cannot read.
///
/// A server page is exactly one `/search` request, so its failure reaches the
/// caller as is and the search can resume from the same cursor. The page can
/// come back empty with a cursor when the filters the server cannot apply
/// (date, kind) dropped all of it.
///
/// A room can turn encrypted between pages. Its cursor is then dropped and the
/// search starts over locally, which the page tells by `searched_on_server`.
pub async fn search_room_messages(
    request: MessageSearchRequest<'_>,
) -> HubResult<MessageSearchPage> {
    // Commands start in the order they were issued, so registering first
    // keeps an older search from superseding a newer one, and lets closing
    // the page cancel everything below.
    let registration = MessageSearchRegistration::begin(request.room_id);
    if request.use_local_index
        && let Some(page) = search_on_index(&request, &registration).await?
    {
        return Ok(page);
    }
    let continues_on_server = request.server_next_batch.is_some();
    let starts_on_server = request.use_server_search && request.anchor_message_id.is_none();
    if (continues_on_server || starts_on_server)
        && let Some(page) = search_on_server(&request, &registration).await?
    {
        return Ok(page);
    }

    let (messages, reached_start) = search_room_timeline(
        request.room_id,
        request.query,
        request.filter,
        request.anchor_message_id.filter(|_| !continues_on_server),
        request.limit,
        request.search_backwards_limit,
        &registration,
    )
    .await?;
    Ok(MessageSearchPage {
        messages,
        reached_start,
        server_next_batch: None,
        searched_on_server: false,
        searched_index: false,
    })
}

/// `None` when the search has to run locally instead. A cancelled search gets
/// an empty page nobody is waiting for any more.
async fn search_on_server(
    request: &MessageSearchRequest<'_>,
    registration: &MessageSearchRegistration<'_>,
) -> HubResult<Option<MessageSearchPage>> {
    let query = request.query.trim();
    let Some(criteria) =
        MessageSearchCriteria::new(query, request.filter).filter(|_| !query.is_empty())
    else {
        return Ok(None);
    };
    let search = async {
        let client = current_client().await?;
        let room = known_room(&client, request.room_id)?;
        if !server_can_read(&room).await {
            return Ok(None);
        }
        if registration.cancel.is_cancelled() {
            return Ok(Some(cancelled_server_page()));
        }
        let search = ServerSearch {
            client: &client,
            room: &room,
            query,
            criteria: &criteria,
            limit: UInt::from(request.limit.clamp(1, 50)),
        };
        search
            .next_page(request.server_next_batch.map(str::to_owned))
            .await
            .map(Some)
    };
    let page = registration
        .cancel
        .run_until_cancelled(search)
        .await
        .unwrap_or_else(|| Ok(Some(cancelled_server_page())))?;
    check_issuing_session()?;
    Ok(page)
}

fn cancelled_server_page() -> MessageSearchPage {
    MessageSearchPage {
        messages: Vec::new(),
        reached_start: false,
        server_next_batch: None,
        searched_on_server: true,
        searched_index: false,
    }
}

/// An unknown state is taken for encrypted: the search term must not reach
/// the server of a room that may be private to its members' devices. The SDK
/// only asks the homeserver while the state is unknown, so this is free for
/// every request after the first.
pub(super) async fn server_can_read(room: &Room) -> bool {
    matches!(
        room.latest_encryption_state().await,
        Ok(EncryptionState::NotEncrypted)
    )
}

struct ServerSearch<'a> {
    client: &'a Client,
    room: &'a Room,
    query: &'a str,
    criteria: &'a MessageSearchCriteria,
    limit: UInt,
}

impl ServerSearch<'_> {
    async fn next_page(&self, next_batch: Option<String>) -> HubResult<MessageSearchPage> {
        // The SDK would otherwise retry a rate limit or a failing server out
        // of sight for up to 15 minutes, with the page just spinning.
        let response = self
            .client
            .send(self.request(next_batch))
            .with_request_config(self.client.request_config().disable_retry())
            .await
            .map_err(|error| HubError::sdk("Failed to search messages", &error))?;
        let own_user_id = self
            .client
            .user_id()
            .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "Not logged in"))?;
        let room_events = response.search_categories.room_events;
        let next_batch = room_events.next_batch.clone();
        let (messages, passed_date_range) = self.messages_in(room_events, own_user_id).await;
        let server_next_batch = next_batch.filter(|_| !passed_date_range);
        Ok(MessageSearchPage {
            messages,
            reached_start: server_next_batch.is_none(),
            server_next_batch,
            searched_on_server: true,
            searched_index: false,
        })
    }

    /// The results that pass the filters, and whether the results went past
    /// the start of the date range.
    async fn messages_in(
        &self,
        room_events: ResultRoomEvents,
        own_user_id: &UserId,
    ) -> (Vec<ChatMessageData>, bool) {
        let mut messages = Vec::new();
        let mut senders = SenderProfiles::default();
        for result in room_events.results {
            let Some(event) = result.result else {
                continue;
            };
            let event = event.cast_ref_unchecked();
            let Some(sender_id) = event.get_field::<OwnedUserId>("sender").ok().flatten() else {
                continue;
            };
            let (name, avatar_url) = senders
                .resolve(self.room, &sender_id, &result.context.profile_info)
                .await;
            let Some(message) = search_result_to_chat_message(event, name, avatar_url, own_user_id)
            else {
                continue;
            };
            // Results come newest first, so none after this is in range.
            if self.criteria.precedes_date_range(&message) {
                return (messages, true);
            }
            if self.criteria.matches_filters(&message) {
                messages.push(message);
            }
        }
        (messages, false)
    }

    fn request(&self, next_batch: Option<String>) -> Request {
        let mut filter = RoomEventFilter::default();
        filter.rooms = Some(vec![self.room.room_id().to_owned()]);
        filter.types = Some(vec!["m.room.message".to_owned()]);
        filter.limit = Some(self.limit);
        let senders = self.criteria.sender_ids();
        if !senders.is_empty() {
            filter.senders = Some(
                senders
                    .iter()
                    .filter_map(|sender| UserId::parse(sender).ok())
                    .collect(),
            );
        }

        // No surrounding events, only the senders' profiles.
        let mut event_context = EventContext::new();
        event_context.before_limit = UInt::MIN;
        event_context.after_limit = UInt::MIN;
        event_context.include_profile = true;

        let mut criteria = Criteria::new(self.query.to_owned());
        criteria.keys = Some(vec![SearchKeys::ContentBody]);
        criteria.filter = filter;
        criteria.order_by = Some(OrderBy::Recent);
        criteria.event_context = event_context;

        let mut categories = Categories::new();
        categories.room_events = Some(criteria);
        let mut request = Request::new(categories);
        request.next_batch = next_batch;
        request
    }
}

/// Names and avatars of result senders, preferring what the server returned
/// with the results, then the members this device knows, then the sender's
/// own member event, then the bare user id. Not every server returns profiles
/// and member lists load lazily, so the member event is often all there is.
#[derive(Default)]
pub(super) struct SenderProfiles(HashMap<OwnedUserId, (String, Option<String>)>);

impl SenderProfiles {
    pub(super) async fn resolve(
        &mut self,
        room: &Room,
        sender_id: &UserId,
        returned: &BTreeMap<OwnedUserId, UserProfile>,
    ) -> (String, Option<String>) {
        if let Some(profile) = returned.get(sender_id)
            && let Some(name) = &profile.displayname
        {
            let resolved = (
                name.clone(),
                profile.avatar_url.as_ref().map(ToString::to_string),
            );
            self.0.insert(sender_id.to_owned(), resolved.clone());
            return resolved;
        }
        if let Some(known) = self.0.get(sender_id) {
            return known.clone();
        }
        let known_member = match room.get_member_no_sync(sender_id).await {
            Ok(Some(member)) => Some((
                member.name().to_owned(),
                member.avatar_url().map(ToString::to_string),
            )),
            _ => None,
        };
        let member = match known_member {
            Some(member) => Some(member),
            None => fetch_member_profile(room, sender_id).await,
        };
        let resolved = member.unwrap_or_else(|| (sender_id.to_string(), None));
        self.0.insert(sender_id.to_owned(), resolved.clone());
        resolved
    }
}

/// A profile only decorates a result, so failing to get it is no reason to
/// retry, nor to fail the page.
async fn fetch_member_profile(room: &Room, sender_id: &UserId) -> Option<(String, Option<String>)> {
    let client = room.client();
    let request = get_state_event_for_key::v3::Request::new(
        room.room_id().to_owned(),
        StateEventType::RoomMember,
        sender_id.to_string(),
    );
    let response = client
        .send(request)
        .with_request_config(client.request_config().disable_retry())
        .await
        .ok()?;
    let member = response
        .into_content()
        .deserialize_as_unchecked::<RoomMemberEventContent>()
        .ok()?;
    Some((
        member.displayname.unwrap_or_else(|| sender_id.to_string()),
        member.avatar_url.as_ref().map(ToString::to_string),
    ))
}

#[cfg(test)]
mod tests {
    use super::{MessageSearchRequest, search_room_messages};
    use crate::client::testing::homeserver::{Requests, Route, routed_client_with_state};
    use crate::client::timeline::queries::cancel_message_search;
    use crate::client::{MAIN_SESSION_TESTS, replace_client_for_tests};
    use crate::dto::{MessageContentKind, MessageSearchFilterData, MessageSearchPage};
    use crate::error::{ErrorCode, HubResult};
    use matrix_sdk::Client;
    use serde_json::{Value, json};
    use std::sync::Arc;
    use std::time::Duration;

    const ROOM: &str = "!server-search:localhost";
    const FOUND_AT: i64 = 1_700_000_000_000;
    const HANGING: Duration = Duration::from_secs(600);

    fn encryption_state() -> Vec<Value> {
        vec![json!({
            "type": "m.room.encryption",
            "state_key": "",
            "sender": "@me:localhost",
            "event_id": "$encryption",
            "origin_server_ts": 1,
            "content": { "algorithm": "m.megolm.v1.aes-sha2" },
        })]
    }

    fn no_encryption_state() -> Vec<Value> {
        vec![json!({
            "type": "m.room.create",
            "state_key": "",
            "sender": "@me:localhost",
            "event_id": "$create",
            "origin_server_ts": 1,
            "content": { "room_version": "11" },
        })]
    }

    fn search_response(next_batch: Option<&str>) -> Route {
        Route::ok(json!({
            "search_categories": { "room_events": {
                "count": 1,
                "next_batch": next_batch,
                "results": [{
                    "rank": 1.0,
                    "result": {
                        "type": "m.room.message",
                        "event_id": "$found",
                        "sender": "@bob:localhost",
                        "origin_server_ts": FOUND_AT,
                        "room_id": ROOM,
                        "content": { "msgtype": "m.text", "body": "needle" },
                    },
                }],
            }},
        }))
    }

    fn matrix_error(status: &'static str, errcode: &str) -> Route {
        Route {
            status,
            body: json!({ "errcode": errcode, "error": "refused" }).to_string(),
            delay: Duration::ZERO,
        }
    }

    fn request<'a>(filter: &'a MessageSearchFilterData) -> MessageSearchRequest<'a> {
        MessageSearchRequest {
            room_id: ROOM,
            query: "needle",
            filter,
            anchor_message_id: None,
            limit: 25,
            search_backwards_limit: 100,
            use_server_search: true,
            use_local_index: false,
            server_next_batch: None,
        }
    }

    async fn client_with(
        state: Vec<Value>,
        search: impl Fn() -> Route + Send + Sync + 'static,
    ) -> (Arc<Client>, Requests) {
        let requests = Requests::default();
        let client = routed_client_with_state(ROOM, state, requests.clone(), move |line| {
            if line.contains("/search") {
                Some(search())
            } else if line.contains("/messages") {
                Some(Route::ok(json!({ "chunk": [], "start": "t" })))
            } else {
                None
            }
        })
        .await;
        (Arc::new(client), requests)
    }

    fn searches(requests: &Requests) -> usize {
        requests
            .beyond_sync()
            .iter()
            .filter(|line| line.contains("/search"))
            .count()
    }

    async fn search_as(
        client: Arc<Client>,
        request: MessageSearchRequest<'_>,
    ) -> HubResult<MessageSearchPage> {
        replace_client_for_tests(Some(client)).await;
        let page = search_room_messages(request).await;
        crate::client::close_timeline(crate::client::TimelineTarget::room(ROOM)).await;
        replace_client_for_tests(None).await;
        page
    }

    #[tokio::test]
    async fn a_page_is_a_single_request_and_hands_back_the_cursor() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let (client, requests) =
            client_with(no_encryption_state(), || search_response(Some("next"))).await;
        let filter = MessageSearchFilterData::default();

        let Ok(page) = search_as(client, request(&filter)).await else {
            panic!("the search should succeed");
        };

        assert!(page.searched_on_server);
        assert_eq!(page.messages.len(), 1);
        assert_eq!(page.server_next_batch.as_deref(), Some("next"));
        assert!(!page.reached_start);
        assert_eq!(searches(&requests), 1);
    }

    #[tokio::test]
    async fn a_sender_the_server_gave_no_profile_for_gets_their_member_event() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let requests = Requests::default();
        let client =
            routed_client_with_state(ROOM, no_encryption_state(), requests.clone(), |line| {
                if line.contains("/search") {
                    Some(search_response(None))
                } else if line.contains("/state/m.room.member/") {
                    Some(Route::ok(
                        json!({ "membership": "join", "displayname": "Bob" }),
                    ))
                } else {
                    None
                }
            })
            .await;
        let filter = MessageSearchFilterData::default();

        let Ok(page) = search_as(Arc::new(client), request(&filter)).await else {
            panic!("the search should succeed");
        };

        assert_eq!(page.messages[0].sender_name, "Bob");
    }

    #[tokio::test]
    async fn a_page_the_filters_emptied_keeps_the_cursor() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let (client, requests) =
            client_with(no_encryption_state(), || search_response(Some("next"))).await;
        let filter = MessageSearchFilterData {
            kinds: vec![MessageContentKind::Image],
            ..Default::default()
        };

        let Ok(page) = search_as(client, request(&filter)).await else {
            panic!("the search should succeed");
        };

        assert!(page.messages.is_empty());
        assert_eq!(page.server_next_batch.as_deref(), Some("next"));
        assert!(!page.reached_start);
        assert_eq!(searches(&requests), 1);
    }

    #[tokio::test]
    async fn passing_the_date_range_ends_the_search() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let (client, _requests) =
            client_with(no_encryption_state(), || search_response(Some("next"))).await;
        let filter = MessageSearchFilterData {
            from_millis: Some(FOUND_AT + 1),
            ..Default::default()
        };

        let Ok(page) = search_as(client, request(&filter)).await else {
            panic!("the search should succeed");
        };

        assert!(page.messages.is_empty());
        assert_eq!(page.server_next_batch, None);
        assert!(page.reached_start);
    }

    #[tokio::test]
    async fn a_room_that_turned_encrypted_restarts_locally_without_sending_the_term() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let (client, requests) =
            client_with(encryption_state(), || search_response(Some("next"))).await;
        let filter = MessageSearchFilterData::default();

        let Ok(page) = search_as(
            client,
            MessageSearchRequest {
                server_next_batch: Some("cursor"),
                ..request(&filter)
            },
        )
        .await
        else {
            panic!("the local search should succeed");
        };

        assert!(!page.searched_on_server);
        assert_eq!(page.server_next_batch, None);
        assert_eq!(searches(&requests), 0);
    }

    #[tokio::test]
    async fn a_local_page_stays_local_whatever_the_setting() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let (client, requests) = client_with(no_encryption_state(), || search_response(None)).await;
        let filter = MessageSearchFilterData::default();

        let _ = search_as(
            client,
            MessageSearchRequest {
                anchor_message_id: Some("$local"),
                ..request(&filter)
            },
        )
        .await;

        assert_eq!(searches(&requests), 0);
    }

    #[tokio::test]
    async fn a_failing_page_reports_its_error_by_kind() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        for (status, errcode, expected) in [
            (
                "429 Too Many Requests",
                "M_LIMIT_EXCEEDED",
                ErrorCode::RateLimited,
            ),
            ("403 Forbidden", "M_FORBIDDEN", ErrorCode::Forbidden),
            ("404 Not Found", "M_UNRECOGNIZED", ErrorCode::Unsupported),
        ] {
            let (client, _requests) =
                client_with(no_encryption_state(), move || matrix_error(status, errcode)).await;
            let filter = MessageSearchFilterData::default();

            let result = search_as(
                client,
                MessageSearchRequest {
                    server_next_batch: Some("cursor"),
                    ..request(&filter)
                },
            )
            .await;

            assert_eq!(result.err().map(|error| error.code), Some(expected));
        }
    }

    #[tokio::test]
    async fn closing_the_page_stops_a_request_in_flight() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let (client, requests) = client_with(no_encryption_state(), || Route {
            delay: HANGING,
            ..search_response(None)
        })
        .await;
        replace_client_for_tests(Some(client)).await;
        let filter = MessageSearchFilterData::default();

        let search = search_room_messages(request(&filter));
        let cancel = async {
            while searches(&requests) == 0 {
                tokio::task::yield_now().await;
            }
            cancel_message_search(ROOM);
        };
        let (page, ()) = tokio::join!(search, cancel);

        replace_client_for_tests(None).await;
        assert!(page.is_ok_and(|page| page.messages.is_empty()));
    }

    #[tokio::test]
    async fn closing_the_page_during_preparation_sends_nothing() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let requests = Requests::default();
        let client = routed_client_with_state(ROOM, Vec::new(), requests.clone(), |line| {
            line.contains("m.room.encryption").then(|| Route {
                delay: HANGING,
                ..matrix_error("404 Not Found", "M_NOT_FOUND")
            })
        })
        .await;
        replace_client_for_tests(Some(Arc::new(client))).await;
        let filter = MessageSearchFilterData::default();

        let search = search_room_messages(request(&filter));
        let cancel = async {
            while requests.beyond_sync().is_empty() {
                tokio::task::yield_now().await;
            }
            cancel_message_search(ROOM);
        };
        let (page, ()) = tokio::join!(search, cancel);

        replace_client_for_tests(None).await;
        assert!(page.is_ok_and(|page| page.messages.is_empty()));
        assert_eq!(searches(&requests), 0);
    }
}
