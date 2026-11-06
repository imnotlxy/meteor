//! What the room list asks the server besides sync.

use crate::rooms::{
    HistoryPage, HistoryUnavailable, INVITE_CHECK_LIST, InvitePage, InvitesUnknown,
    JoinedRoomsUnknown, RoomHistory, ServerRooms,
};
use meteor_net::{Net, NetError};
use ruma::{
    EventId, OwnedRoomId, RoomId, UInt,
    api::{
        Direction,
        client::{
            filter::RoomEventFilter, membership::joined_rooms, message::get_message_events,
            room::get_room_event, sync::sync_events::v5,
        },
    },
    events::AnySyncTimelineEvent,
    serde::Raw,
};
use std::{collections::BTreeSet, time::Duration};

/// [`ServerRooms`] and [`RoomHistory`] over the account's connection.
#[derive(Clone)]
pub(super) struct ServerApi(pub(super) Net);

impl ServerRooms for ServerApi {
    async fn joined_rooms(&self) -> Result<BTreeSet<OwnedRoomId>, JoinedRoomsUnknown> {
        let response = self.0.send(joined_rooms::v3::Request::new()).await;
        response
            .map(|response| response.joined_rooms.into_iter().collect())
            .map_err(|_| JoinedRoomsUnknown)
    }

    async fn invites(&self, wanted: usize) -> Result<InvitePage, InvitesUnknown> {
        let response = self.0.send(invite_check_request(wanted)).await;
        let response = response.map_err(|error| match refuses_sliding_sync(&error) {
            true => InvitesUnknown::Unsupported,
            false => InvitesUnknown::Failed,
        })?;
        let Some(list) = response.lists.get(INVITE_CHECK_LIST) else {
            return Err(InvitesUnknown::Unsupported);
        };
        Ok(InvitePage {
            count: usize::try_from(list.count).unwrap_or(usize::MAX),
            rooms: response.rooms.keys().cloned().collect(),
        })
    }
}

/// [`crate::rooms::invite_check_body`], as the request that sends it.
fn invite_check_request(rooms: usize) -> v5::Request {
    let body = crate::rooms::invite_check_body(rooms);
    let mut request = v5::Request::new();
    request.conn_id = body["conn_id"].as_str().map(ToOwned::to_owned);
    request.timeout = Some(Duration::ZERO);
    let mut filters = v5::request::ListFilters::default();
    filters.is_invite = Some(true);
    let mut list = v5::request::List::default();
    list.ranges = vec![(
        UInt::MIN,
        UInt::try_from(rooms.saturating_sub(1)).unwrap_or(UInt::MAX),
    )];
    list.filters = Some(filters);
    list.room_details.timeline_limit = UInt::MIN;
    request.lists.insert(INVITE_CHECK_LIST.to_owned(), list);
    request
}

fn refuses_sliding_sync(error: &NetError) -> bool {
    is_not_found(error)
}

fn is_not_found(error: &NetError) -> bool {
    error.status().is_some_and(|status| status.as_u16() == 404)
}

impl RoomHistory for ServerApi {
    async fn page(
        &self,
        room_id: &RoomId,
        from: &str,
        limit: u16,
    ) -> Result<HistoryPage, HistoryUnavailable> {
        let mut request =
            get_message_events::v3::Request::new(room_id.to_owned(), Direction::Backward);
        request.from = Some(from.to_owned());
        request.limit = limit.into();
        request.filter = RoomEventFilter::default();
        let response = self.0.send(request).await.map_err(|_| HistoryUnavailable)?;
        Ok(HistoryPage {
            events: response
                .chunk
                .into_iter()
                .map(Raw::cast_unchecked)
                .collect(),
            end: response.end,
        })
    }

    async fn event(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Result<Option<Raw<AnySyncTimelineEvent>>, HistoryUnavailable> {
        let request = get_room_event::v3::Request::new(room_id.to_owned(), event_id.to_owned());
        match self.0.send(request).await {
            Ok(response) => Ok(Some(response.event.cast_unchecked())),
            Err(error) if is_not_found(&error) => Ok(None),
            Err(_) => Err(HistoryUnavailable),
        }
    }
}
