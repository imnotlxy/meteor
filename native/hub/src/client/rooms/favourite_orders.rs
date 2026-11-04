//! The order of favourite rooms, kept in the `order` field of their
//! `m.favourite` tag so every client of the account lists them alike.
//!
//! The room list computes the new orders itself and sends only the rooms
//! whose order changes; this module reads and writes them.

use crate::client::{rooms::lookup::joined_room, session::lifecycle::current_client};
use crate::dto::FavouriteOrderData;
use crate::error::{HubError, HubResult};
use futures_util::future::join_all;
use http::Method;
use matrix_sdk::{
    Room,
    bytes::BufMut,
    ruma::{
        api::{
            Metadata, OutgoingRequest, auth_scheme::AuthScheme, client::tag::create_tag,
            error::IntoHttpError, path_builder::PathBuilder,
        },
        events::{RoomAccountDataEventType, tag::TagName},
    },
};
use serde_json::{Map, Value};

/// The room's place among the favourites, `None` when it is no favourite or
/// carries no order, which the spec sorts after every ordered room.
pub(in crate::client) async fn room_favourite_order(room: &Room) -> Option<f64> {
    if !room.is_favourite() {
        return None;
    }
    room.tags()
        .await
        .ok()
        .flatten()?
        .get(&TagName::Favorite)?
        .order
}

/// The spec restricts tag orders to numbers between 0 and 1.
fn validate_order(order: f64) -> HubResult<()> {
    if (0.0..=1.0).contains(&order) {
        Ok(())
    } else {
        Err(HubError::invalid(format!(
            "Favourite order {order} is outside 0..=1"
        )))
    }
}

/// Writes the new order into the favourite tag of every listed room, all
/// rooms at once. Every write is waited for, so none of them can still reach
/// the server after this returns, and the first failure is returned; sync
/// brings the other rooms to whatever the server kept.
pub async fn set_room_favourite_orders(orders: &[FavouriteOrderData]) -> HubResult<()> {
    let client = current_client().await?;
    let mut rooms = Vec::with_capacity(orders.len());
    for entry in orders {
        validate_order(entry.order)?;
        rooms.push((joined_room(&client, &entry.room_id)?, entry.order));
    }
    join_all(
        rooms
            .iter()
            .map(|(room, order)| write_favourite_order(room, *order)),
    )
    .await
    .into_iter()
    .collect()
}

/// Changes only the `order` of the room's favourite tag: the tag's other
/// fields and the room's other tags stay as they are. A room that is no
/// favourite any more is left alone rather than made one again.
async fn write_favourite_order(room: &Room, order: f64) -> HubResult<()> {
    let Some(mut tag) = stored_favourite_tag(room).await? else {
        return Ok(());
    };
    tag.insert("order".to_owned(), Value::from(order));
    let client = room.client();
    let user_id = client
        .user_id()
        .ok_or_else(|| HubError::invalid("Not logged in"))?
        .to_owned();
    let request = FavouriteTagWrite {
        request: create_tag::v3::Request::new(
            user_id,
            room.room_id().to_owned(),
            TagName::Favorite.to_string(),
            Default::default(),
        ),
        tag,
    };
    client
        .send(request)
        .await
        .map(|_| ())
        .map_err(|error| HubError::sdk("Failed to update favourite order", &error))
}

/// The room's `m.favourite` tag as sync stored it, with every field the
/// typed tags drop, or `None` when the room has no such tag.
async fn stored_favourite_tag(room: &Room) -> HubResult<Option<Map<String, Value>>> {
    let tags = room
        .account_data(RoomAccountDataEventType::Tag)
        .await
        .map_err(|error| HubError::sdk("Failed to read room tags", &error))?;
    let Some(tags) = tags else {
        return Ok(None);
    };
    let content = tags
        .get_field::<Value>("content")
        .map_err(|error| HubError::sdk("Failed to read room tags", &error))?;
    Ok(content
        .as_ref()
        .and_then(|content| content.get("tags"))
        .and_then(|tags| tags.get(TagName::Favorite.to_string()))
        .and_then(Value::as_object)
        .cloned())
}

/// Puts a tag with exactly the given fields, which the SDK's typed tag info
/// cannot carry.
#[derive(Clone, Debug)]
struct FavouriteTagWrite {
    request: create_tag::v3::Request,
    tag: Map<String, Value>,
}

impl Metadata for FavouriteTagWrite {
    const METHOD: Method = create_tag::v3::Request::METHOD;
    const RATE_LIMITED: bool = create_tag::v3::Request::RATE_LIMITED;
    type Authentication = <create_tag::v3::Request as Metadata>::Authentication;
    type PathBuilder = <create_tag::v3::Request as Metadata>::PathBuilder;
    const PATH_BUILDER: Self::PathBuilder = create_tag::v3::Request::PATH_BUILDER;
}

impl OutgoingRequest for FavouriteTagWrite {
    type EndpointError = <create_tag::v3::Request as OutgoingRequest>::EndpointError;
    type IncomingResponse = create_tag::v3::Response;

    fn try_into_http_request<T: Default + BufMut + AsRef<[u8]>>(
        self,
        base_url: &str,
        authentication_input: <Self::Authentication as AuthScheme>::Input<'_>,
        path_builder_input: <Self::PathBuilder as PathBuilder>::Input<'_>,
    ) -> Result<http::Request<T>, IntoHttpError> {
        let (parts, _) = self
            .request
            .try_into_http_request::<Vec<u8>>(base_url, authentication_input, path_builder_input)?
            .into_parts();
        let mut body = T::default();
        body.put_slice(&serde_json::to_vec(&self.tag)?);
        Ok(http::Request::from_parts(parts, body))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn orders_outside_the_unit_interval_are_refused() {
        assert!(validate_order(0.0).is_ok());
        assert!(validate_order(0.5).is_ok());
        assert!(validate_order(1.0).is_ok());
        assert!(validate_order(-0.1).is_err());
        assert!(validate_order(1.5).is_err());
        assert!(validate_order(f64::NAN).is_err());
    }

    #[test]
    fn the_tag_write_puts_every_field_of_the_tag() {
        use matrix_sdk::ruma::{
            api::{SupportedVersions, auth_scheme::SendAccessToken},
            owned_room_id, owned_user_id,
        };
        use serde_json::json;

        let Value::Object(tag) = json!({"order": 0.25, "u.colour": "teal"}) else {
            unreachable!("the tag is an object");
        };
        let write = FavouriteTagWrite {
            request: create_tag::v3::Request::new(
                owned_user_id!("@me:localhost"),
                owned_room_id!("!room:localhost"),
                TagName::Favorite.to_string(),
                Default::default(),
            ),
            tag,
        };
        let versions = SupportedVersions::from_parts(&["v1.11".to_owned()], &Default::default());
        let request = match write.try_into_http_request::<Vec<u8>>(
            "https://localhost",
            SendAccessToken::IfRequired("token"),
            std::borrow::Cow::Owned(versions),
        ) {
            Ok(request) => request,
            Err(error) => panic!("building the request failed: {error:?}"),
        };
        let body: Value = match serde_json::from_slice(request.body()) {
            Ok(body) => body,
            Err(error) => panic!("the body is no JSON: {error:?}"),
        };

        assert_eq!(request.method(), Method::PUT);
        assert_eq!(
            request.uri().path(),
            "/_matrix/client/v3/user/@me:localhost/rooms/!room:localhost/tags/m.favourite",
        );
        assert_eq!(body, json!({"order": 0.25, "u.colour": "teal"}));
    }

    /// A logged-in client on the private homeserver from `mt-hs up`, with a
    /// new room of its own.
    async fn live_client_with_room() -> (matrix_sdk::Client, Room) {
        use matrix_sdk::{
            Client, ruma::api::client::room::create_room::v3::Request as CreateRoomRequest,
        };

        let homeserver = match std::env::var("METEOR_TEST_HOMESERVER") {
            Ok(url) => url,
            Err(_) => panic!("set METEOR_TEST_HOMESERVER to a private homeserver from `mt-hs up`"),
        };
        let client = match Client::builder().homeserver_url(&homeserver).build().await {
            Ok(client) => client,
            Err(error) => panic!("building the client failed: {error:?}"),
        };
        if let Err(error) = client
            .matrix_auth()
            .login_username("tpl2", "tpl2-pass")
            .send()
            .await
        {
            panic!("login failed: {error:?}");
        }
        match client.create_room(CreateRoomRequest::new()).await {
            Ok(room) => (client, room),
            Err(error) => panic!("creating a room failed: {error:?}"),
        }
    }

    /// Syncs once past [since] and returns the token to continue from.
    async fn live_sync(client: &matrix_sdk::Client, since: Option<String>) -> String {
        use matrix_sdk::config::SyncSettings;

        let settings = match since {
            Some(token) => SyncSettings::default().token(token),
            None => SyncSettings::default(),
        };
        match client.sync_once(settings).await {
            Ok(response) => response.next_batch,
            Err(error) => panic!("syncing failed: {error:?}"),
        }
    }

    /// Writes an order through the hub's own function on a real homeserver
    /// and reads it back from what sync stored:
    ///
    /// ```text
    /// mt-hs up favourites               # prints HS=http://localhost:PORT
    /// METEOR_TEST_HOMESERVER=http://localhost:PORT \
    ///     cargo nextest run -p hub --run-ignored only -E 'test(/live_favourite_order/)'
    /// mt-hs down favourites
    /// ```
    #[tokio::test]
    #[ignore = "needs METEOR_TEST_HOMESERVER from `mt-hs up`"]
    async fn live_favourite_order_is_written_and_read_back() {
        let (client, room) = live_client_with_room().await;
        if let Err(error) = room.set_is_favourite(true, None).await {
            panic!("favouriting the room failed: {error:?}");
        }
        let token = live_sync(&client, None).await;

        let first = write_favourite_order(&room, 0.25).await;
        let token = live_sync(&client, Some(token)).await;
        let first_read = room_favourite_order(&room).await;

        let second = write_favourite_order(&room, 0.75).await;
        live_sync(&client, Some(token)).await;
        let second_read = room_favourite_order(&room).await;
        let _ = room.leave().await;

        if let Err(error) = first.and(second) {
            panic!("writing the tag failed: {}", error.message);
        }
        assert_eq!(first_read, Some(0.25));
        assert_eq!(second_read, Some(0.75));
    }

    /// A reorder leaves the room's other tags, set here behind the SDK's
    /// back, as they were; in particular `m.lowpriority`, which the SDK's
    /// favourite toggle removes. Continuwuity stores only the typed fields of
    /// a tag, so the favourite tag's own extra fields are covered by
    /// `the_tag_write_puts_every_field_of_the_tag` instead. Run like
    /// `live_favourite_order_is_written_and_read_back`.
    #[tokio::test]
    #[ignore = "needs METEOR_TEST_HOMESERVER from `mt-hs up`"]
    async fn live_favourite_order_leaves_the_other_tags_alone() {
        use serde_json::json;

        let (client, room) = live_client_with_room().await;
        let tags = [
            ("m.favourite", json!({"order": 0.5})),
            ("m.lowpriority", json!({"order": 0.3})),
            ("u.work", json!({"order": 0.7})),
        ];
        let (Some(user_id), Some(access_token)) = (client.user_id(), client.access_token()) else {
            panic!("the client is not logged in");
        };
        for (tag, info) in &tags {
            let url = format!(
                "{}_matrix/client/v3/user/{user_id}/rooms/{}/tags/{tag}",
                client.homeserver(),
                room.room_id(),
            );
            let response = client
                .http_client()
                .put(url)
                .bearer_auth(&access_token)
                .header("Content-Type", "application/json")
                .body(info.to_string())
                .send()
                .await;
            match response {
                Ok(response) if response.status().is_success() => {}
                Ok(response) => panic!("putting {tag} failed: {}", response.status()),
                Err(error) => panic!("putting {tag} failed: {error:?}"),
            }
        }
        let token = live_sync(&client, None).await;

        let written = write_favourite_order(&room, 0.25).await;
        live_sync(&client, Some(token)).await;
        let stored = match room.account_data(RoomAccountDataEventType::Tag).await {
            Ok(Some(raw)) => raw.get_field::<Value>("content"),
            Ok(None) => panic!("the room has no tags"),
            Err(error) => panic!("reading the tags failed: {error:?}"),
        };
        let _ = room.leave().await;

        if let Err(error) = written {
            panic!("writing the tag failed: {}", error.message);
        }
        let stored = match stored {
            Ok(Some(content)) => content,
            other => panic!("the tags have no content: {other:?}"),
        };
        assert_eq!(
            stored["tags"],
            json!({
                "m.favourite": {"order": 0.25},
                "m.lowpriority": {"order": 0.3},
                "u.work": {"order": 0.7},
            }),
        );
    }
}
