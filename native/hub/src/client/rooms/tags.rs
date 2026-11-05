//! Room tags read and written as raw JSON.
//!
//! The SDK's typed `TagInfo` keeps only `order`, so writing a tag through it
//! would drop any other field another client stored on it. Changing a tag
//! here instead starts from the tag as sync stored it, or from the tags the
//! homeserver holds right now when sync may not have caught up with a write.

use crate::error::{HubError, HubResult};
use http::Method;
use matrix_sdk::{
    Room,
    bytes::BufMut,
    config::RequestConfig,
    ruma::{
        api::{
            EndpointError, IncomingResponse, Metadata, OutgoingRequest,
            auth_scheme::AuthScheme,
            client::tag::{create_tag, delete_tag, get_tags},
            error::{DeserializationError, FromHttpResponseError, IntoHttpError},
            path_builder::PathBuilder,
        },
        events::RoomAccountDataEventType,
    },
};
use serde::Deserialize;
use serde_json::{Map, Value};

/// Every tag of the room by name, each with all the fields sync stored for
/// it; empty when the room has no tags.
pub(in crate::client) async fn stored_tags(room: &Room) -> HubResult<Map<String, Value>> {
    let tags = room
        .account_data(RoomAccountDataEventType::Tag)
        .await
        .map_err(|error| HubError::sdk("Failed to read room tags", &error))?;
    let Some(tags) = tags else {
        return Ok(Map::new());
    };
    let content = tags
        .get_field::<Value>("content")
        .map_err(|error| HubError::sdk("Failed to read room tags", &error))?;
    Ok(content
        .and_then(|mut content| content.get_mut("tags").map(Value::take))
        .and_then(|tags| match tags {
            Value::Object(tags) => Some(tags),
            _ => None,
        })
        .unwrap_or_default())
}

/// Every tag of the room by name as the homeserver holds it right now, each
/// with all its fields. Unlike [`stored_tags`] this sees a write sync has not
/// brought back yet.
pub(in crate::client) async fn fetched_tags(room: &Room) -> HubResult<Map<String, Value>> {
    let client = room.client();
    let user_id = client
        .user_id()
        .ok_or_else(|| HubError::invalid("Not logged in"))?
        .to_owned();
    let request = RawTagsRead(get_tags::v3::Request::new(
        user_id,
        room.room_id().to_owned(),
    ));
    client
        .send(request)
        .with_request_config(interactive_request_config())
        .await
        .map(|response| response.tags)
        .map_err(|error| HubError::sdk("Failed to read room tags", &error))
}

/// The room's tag [name] as sync stored it, or `None` when the room has no
/// such tag.
pub(in crate::client) async fn stored_tag(
    room: &Room,
    name: &str,
) -> HubResult<Option<Map<String, Value>>> {
    Ok(stored_tags(room)
        .await?
        .remove(name)
        .and_then(|tag| match tag {
            Value::Object(tag) => Some(tag),
            _ => None,
        }))
}

/// Puts tag [name] on the room with exactly the fields of [tag].
pub(in crate::client) async fn put_tag(
    room: &Room,
    name: &str,
    tag: Map<String, Value>,
) -> HubResult<()> {
    let client = room.client();
    let user_id = client
        .user_id()
        .ok_or_else(|| HubError::invalid("Not logged in"))?
        .to_owned();
    let request = RawTagWrite {
        request: create_tag::v3::Request::new(
            user_id,
            room.room_id().to_owned(),
            name.to_owned(),
            Default::default(),
        ),
        tag,
    };
    client
        .send(request)
        .with_request_config(interactive_request_config())
        .await
        .map(|_| ())
        .map_err(|error| HubError::sdk("Failed to update room tag", &error))
}

pub(in crate::client) async fn remove_tag(room: &Room, name: &str) -> HubResult<()> {
    let client = room.client();
    let user_id = client
        .user_id()
        .ok_or_else(|| HubError::invalid("Not logged in"))?
        .to_owned();
    let request = delete_tag::v3::Request::new(user_id, room.room_id().to_owned(), name.to_owned());
    client
        .send(request)
        .with_request_config(interactive_request_config())
        .await
        .map(|_| ())
        .map_err(|error| HubError::sdk("Failed to remove room tag", &error))
}

/// Someone waits for tag changes, and folder edits queue behind each other,
/// so a failing server has to be reported rather than retried for the SDK's
/// default of minutes. A failed edit can simply be made again.
fn interactive_request_config() -> RequestConfig {
    RequestConfig::short_retry()
}

/// Puts a tag with exactly the given fields, which the SDK's typed tag info
/// cannot carry.
#[derive(Clone, Debug)]
struct RawTagWrite {
    request: create_tag::v3::Request,
    tag: Map<String, Value>,
}

impl Metadata for RawTagWrite {
    const METHOD: Method = create_tag::v3::Request::METHOD;
    const RATE_LIMITED: bool = create_tag::v3::Request::RATE_LIMITED;
    type Authentication = <create_tag::v3::Request as Metadata>::Authentication;
    type PathBuilder = <create_tag::v3::Request as Metadata>::PathBuilder;
    const PATH_BUILDER: Self::PathBuilder = create_tag::v3::Request::PATH_BUILDER;
}

impl OutgoingRequest for RawTagWrite {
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

/// Reads the tags with all their fields, which the typed response drops.
#[derive(Clone, Debug)]
struct RawTagsRead(get_tags::v3::Request);

impl Metadata for RawTagsRead {
    const METHOD: Method = get_tags::v3::Request::METHOD;
    const RATE_LIMITED: bool = get_tags::v3::Request::RATE_LIMITED;
    type Authentication = <get_tags::v3::Request as Metadata>::Authentication;
    type PathBuilder = <get_tags::v3::Request as Metadata>::PathBuilder;
    const PATH_BUILDER: Self::PathBuilder = get_tags::v3::Request::PATH_BUILDER;
}

impl OutgoingRequest for RawTagsRead {
    type EndpointError = <get_tags::v3::Request as OutgoingRequest>::EndpointError;
    type IncomingResponse = RawTagsResponse;

    fn try_into_http_request<T: Default + BufMut + AsRef<[u8]>>(
        self,
        base_url: &str,
        authentication_input: <Self::Authentication as AuthScheme>::Input<'_>,
        path_builder_input: <Self::PathBuilder as PathBuilder>::Input<'_>,
    ) -> Result<http::Request<T>, IntoHttpError> {
        self.0
            .try_into_http_request(base_url, authentication_input, path_builder_input)
    }
}

#[derive(Deserialize)]
struct RawTagsResponse {
    #[serde(default)]
    tags: Map<String, Value>,
}

impl IncomingResponse for RawTagsResponse {
    type EndpointError = <get_tags::v3::Request as OutgoingRequest>::EndpointError;

    fn try_from_http_response<T: AsRef<[u8]>>(
        response: http::Response<T>,
    ) -> Result<Self, FromHttpResponseError<Self::EndpointError>> {
        if response.status().is_client_error() || response.status().is_server_error() {
            return Err(FromHttpResponseError::Server(
                Self::EndpointError::from_http_response(response),
            ));
        }
        serde_json::from_slice(response.body().as_ref()).map_err(|error| {
            FromHttpResponseError::Deserialization(DeserializationError::Json(error))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk::ruma::{
        api::{SupportedVersions, auth_scheme::SendAccessToken},
        events::tag::TagName,
        owned_room_id, owned_user_id,
    };
    use serde_json::json;

    fn request_for(name: &str, tag: Value) -> http::Request<Vec<u8>> {
        let Value::Object(tag) = tag else {
            unreachable!("the tag is an object");
        };
        let write = RawTagWrite {
            request: create_tag::v3::Request::new(
                owned_user_id!("@me:localhost"),
                owned_room_id!("!room:localhost"),
                name.to_owned(),
                Default::default(),
            ),
            tag,
        };
        let versions = SupportedVersions::from_parts(&["v1.11".to_owned()], &Default::default());
        match write.try_into_http_request::<Vec<u8>>(
            "https://localhost",
            SendAccessToken::IfRequired("token"),
            std::borrow::Cow::Owned(versions),
        ) {
            Ok(request) => request,
            Err(error) => panic!("building the request failed: {error:?}"),
        }
    }

    fn body_of(request: &http::Request<Vec<u8>>) -> Value {
        match serde_json::from_slice(request.body()) {
            Ok(body) => body,
            Err(error) => panic!("the body is no JSON: {error:?}"),
        }
    }

    #[test]
    fn the_tag_write_puts_every_field_of_the_tag() {
        let request = request_for(
            TagName::Favorite.as_ref(),
            json!({"order": 0.25, "u.colour": "teal"}),
        );

        assert_eq!(request.method(), Method::PUT);
        assert_eq!(
            request.uri().path(),
            "/_matrix/client/v3/user/@me:localhost/rooms/!room:localhost/tags/m.favourite",
        );
        assert_eq!(
            body_of(&request),
            json!({"order": 0.25, "u.colour": "teal"})
        );
    }

    #[test]
    fn the_tags_read_keeps_every_field_of_each_tag() {
        let response = http::Response::new(
            json!({"tags": {"u.Work": {"order": 0.25, "x.colour": "teal"}}})
                .to_string()
                .into_bytes(),
        );

        let tags = RawTagsResponse::try_from_http_response(response).map(|read| read.tags);

        assert_eq!(
            tags.ok().map(Value::Object),
            Some(json!({"u.Work": {"order": 0.25, "x.colour": "teal"}})),
        );
    }

    #[test]
    fn a_refused_tags_read_is_a_server_error() {
        let mut response = http::Response::new(br#"{"errcode":"M_FORBIDDEN"}"#.to_vec());
        *response.status_mut() = http::StatusCode::FORBIDDEN;

        assert!(matches!(
            RawTagsResponse::try_from_http_response(response),
            Err(FromHttpResponseError::Server(_)),
        ));
    }

    #[test]
    fn a_user_tag_name_is_escaped_in_the_path() {
        let request = request_for("u.Work stuff/2", json!({}));

        assert_eq!(
            request.uri().path(),
            "/_matrix/client/v3/user/@me:localhost/rooms/!room:localhost/tags/u.Work%20stuff%2F2",
        );
        assert_eq!(body_of(&request), json!({}));
    }
}
