//! The commands of the search domain.

use super::Call;
use super::support::room_of;
use meteor_dto::{
    GlobalMessageSearchArgs, GlobalMessageSearchPage, HubResult, MessageSearchArgs,
    MessageSearchPage, RoomArgs, SearchIndexCoverageData,
};
use meteor_matrix::search::{GlobalMessageSearchRequest, MessageSearchRequest};

fn search_request(args: MessageSearchArgs) -> MessageSearchRequest {
    MessageSearchRequest {
        room_id: args.room_id,
        query: args.query,
        filter: args.filter,
        anchor_message_id: args.anchor_message_id,
        limit: args.limit,
        search_backwards_limit: args.search_backwards_limit,
        use_server_search: args.use_server_search,
        use_local_index: args.use_local_index,
        server_next_batch: args.server_next_batch,
    }
}

fn global_search_request(args: GlobalMessageSearchArgs) -> GlobalMessageSearchRequest {
    GlobalMessageSearchRequest {
        query: args.query,
        filter: args.filter,
        limit: args.limit,
        use_server_search: args.use_server_search,
        cursor: args.cursor,
    }
}

pub(super) async fn message_search(
    call: Call<'_>,
    args: MessageSearchArgs,
) -> HubResult<MessageSearchPage> {
    let page = call
        .session()?
        .search_messages(search_request(args))
        .await?;
    // What it found is of an account that may have ended meanwhile.
    call.account()?;
    Ok(page)
}

pub(super) async fn message_search_cancel(call: Call<'_>, args: RoomArgs) -> HubResult<()> {
    call.session()?.search.cancel(&room_of(&args)?);
    Ok(())
}

pub(super) async fn global_message_search(
    call: Call<'_>,
    args: GlobalMessageSearchArgs,
) -> HubResult<GlobalMessageSearchPage> {
    let page = call
        .session()?
        .search_all_messages(global_search_request(args))
        .await?;
    // What it found is of an account that may have ended meanwhile.
    call.account()?;
    Ok(page)
}

pub(super) async fn global_message_search_cancel(call: Call<'_>) -> HubResult<()> {
    call.session()?.search.cancel_global();
    Ok(())
}

pub(super) async fn search_index_coverage(
    call: Call<'_>,
    args: RoomArgs,
) -> HubResult<SearchIndexCoverageData> {
    let coverage = call.session()?.search.coverage(&room_of(&args)?).await;
    Ok(coverage)
}
