use crate::signals::DirectChatUserData;

pub fn direct_chat_users(query: &str) -> (Vec<DirectChatUserData>, bool) {
    let normalized_query = query.trim();
    if normalized_query.is_empty() {
        return (recommended_users(), false);
    }

    let lowered = normalized_query.to_lowercase();
    let users = search_users()
        .into_iter()
        .filter(|user| {
            user.display_name.to_lowercase().contains(&lowered)
                || user.mxid.to_lowercase().contains(&lowered)
        })
        .collect();
    (users, true)
}

fn recommended_users() -> Vec<DirectChatUserData> {
    (1..=10)
        .map(|index| DirectChatUserData {
            display_name: format!("Recommended User {index}"),
            mxid: format!("@recommended_user_{index}:matrix.org"),
        })
        .collect()
}

fn search_users() -> Vec<DirectChatUserData> {
    (1..=10)
        .map(|index| DirectChatUserData {
            display_name: format!("Search User {index}"),
            mxid: format!("@search_user_{index}:matrix.org"),
        })
        .collect()
}
