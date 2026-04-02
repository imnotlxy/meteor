use crate::signals::DiscoverRoomData;

pub fn discover_rooms(homeserver: &str, query: &str) -> Vec<DiscoverRoomData> {
    let items = vec![
        DiscoverRoomData {
            name: "Design Collective".to_owned(),
            alias: format!("#design_collective:{homeserver}"),
        },
        DiscoverRoomData {
            name: "Engineering Daily".to_owned(),
            alias: format!("#engineering_daily:{homeserver}"),
        },
        DiscoverRoomData {
            name: "Product Feedback".to_owned(),
            alias: format!("#product_feedback:{homeserver}"),
        },
        DiscoverRoomData {
            name: "Music Lounge".to_owned(),
            alias: format!("#music_lounge:{homeserver}"),
        },
        DiscoverRoomData {
            name: "Rust Learners".to_owned(),
            alias: format!("#rust_learners:{homeserver}"),
        },
        DiscoverRoomData {
            name: "Flutter Builders".to_owned(),
            alias: format!("#flutter_builders:{homeserver}"),
        },
        DiscoverRoomData {
            name: "Weekend Gaming".to_owned(),
            alias: format!("#weekend_gaming:{homeserver}"),
        },
        DiscoverRoomData {
            name: "Matrix Newcomers".to_owned(),
            alias: format!("#matrix_newcomers:{homeserver}"),
        },
    ];

    let normalized_query = query.trim().to_lowercase();
    if normalized_query.is_empty() {
        return items;
    }

    items
        .into_iter()
        .filter(|room| {
            room.name.to_lowercase().contains(&normalized_query)
                || room.alias.to_lowercase().contains(&normalized_query)
        })
        .collect()
}
