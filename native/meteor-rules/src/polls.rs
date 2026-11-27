//! Who may end a poll, which votes count, and what a poll asks once its
//! edits are in.
//!
//! MSC3381 only accepts an end from the poll's creator or from someone
//! allowed to redact other people's events, closes the poll to votes from
//! that end on, and to edits as well. Late events change nothing about that:
//! a vote or edit sent before the end counts even when it arrives after it.
//!
//! Each response is a voter's whole choice, and only their latest one counts.
//! A response naming an answer the poll does not have is spoiled and counts
//! as no choice; of a longer one than the poll allows only the first answers
//! count.

use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedUserId, UserId,
    events::{
        poll::{start::PollKind, unstable_start::UnstablePollStartContentBlock},
        room::power_levels::RoomPowerLevels,
    },
};
use std::collections::{BTreeSet, HashMap};

/// What a poll asks.
#[derive(Clone, Debug, PartialEq)]
pub struct PollContent {
    pub question: String,
    pub kind: PollKind,
    pub max_selections: u64,
    pub answers: Vec<PollAnswer>,
    pub is_edited: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct PollAnswer {
    pub id: String,
    pub text: String,
}

impl PollContent {
    fn new(poll: &UnstablePollStartContentBlock, is_edited: bool) -> Self {
        Self {
            question: poll.question.text.clone(),
            kind: poll.kind.clone(),
            max_selections: poll.max_selections.into(),
            answers: poll
                .answers
                .iter()
                .map(|answer| PollAnswer {
                    id: answer.id.clone(),
                    text: answer.text.clone(),
                })
                .collect(),
            is_edited,
        }
    }
}

/// A poll as it is shown.
#[derive(Clone, Debug, PartialEq)]
pub struct ResolvedPoll {
    pub content: PollContent,
    /// Voters per answer id.
    pub votes: HashMap<String, Vec<String>>,
    pub is_closed: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct PollResponse {
    pub sender: OwnedUserId,
    pub timestamp: MilliSecondsSinceUnixEpoch,
    pub answers: Vec<String>,
}

/// A valid edit of a poll.
pub struct PollEdit {
    pub timestamp: MilliSecondsSinceUnixEpoch,
    pub poll: UnstablePollStartContentBlock,
}

/// What relates to a poll, without anything redacted. `responses` come
/// oldest first, as of two votes of one sender sent in the same millisecond
/// the later one in that order wins.
#[derive(Default)]
pub struct PollRelations {
    /// When the poll was ended, by accepted ends only.
    pub end_times: Vec<MilliSecondsSinceUnixEpoch>,
    /// This client is sending an end that is not back yet. It will be later
    /// than every vote at hand, so all of them count.
    pub own_end_pending: bool,
    pub edits: Vec<PollEdit>,
    pub responses: Vec<PollResponse>,
    /// The latest vote this client is sending, with its `timestamp` unused:
    /// the server will stamp it later than every vote of its sender at hand,
    /// whatever this device's clock says, and after any end at hand. That
    /// holds for one the server took already too: its event comes after
    /// every event the server ordered before it, so an end at hand without
    /// it came first.
    pub own_vote_pending: Option<PollResponse>,
}

/// MSC3381: the poll's creator, or anyone allowed to redact others' events.
/// Without power levels only the creator is trusted.
pub fn may_end_poll(
    sender: &UserId,
    creator: &UserId,
    power_levels: Option<&RoomPowerLevels>,
) -> bool {
    sender == creator
        || power_levels
            .is_some_and(|power_levels| power_levels.user_can_redact_event_of_other(sender))
}

/// The poll `original` with everything that relates to it applied. The
/// earliest accepted end is the one that closes it, and of the edits sent
/// before that the latest wins.
pub fn resolve_poll(
    original: &UnstablePollStartContentBlock,
    relations: &PollRelations,
) -> ResolvedPoll {
    let end_time = relations.end_times.iter().min().copied();
    let latest_edit = relations
        .edits
        .iter()
        .filter(|edit| end_time.is_none_or(|end| edit.timestamp < end))
        .max_by_key(|edit| edit.timestamp);
    let poll = latest_edit.map_or(original, |edit| &edit.poll);
    ResolvedPoll {
        content: PollContent::new(poll, latest_edit.is_some()),
        votes: count_votes(poll, relations, end_time),
        is_closed: end_time.is_some() || relations.own_end_pending,
    }
}

/// `voter`'s whole choice once they tapped `answer`: a single choice poll
/// takes it instead, a multiple choice one toggles it. `None` when the poll
/// has no such answer, or the toggle would choose more than it allows.
pub fn choice_after_tapping(
    poll: &ResolvedPoll,
    voter: &UserId,
    answer: &str,
) -> Option<Vec<String>> {
    let answers = &poll.content.answers;
    if !answers.iter().any(|known| known.id == answer) {
        return None;
    }
    if poll.content.max_selections <= 1 {
        return Some(vec![answer.to_owned()]);
    }
    let is_chosen = |id: &str| {
        poll.votes
            .get(id)
            .is_some_and(|voters| voters.iter().any(|known| known == voter.as_str()))
    };
    let chosen = answers.iter().filter(|known| is_chosen(&known.id));
    let mut choice = chosen.map(|known| known.id.clone()).collect::<Vec<_>>();
    if let Some(at) = choice.iter().position(|id| id == answer) {
        choice.remove(at);
        return Some(choice);
    }
    if u64::try_from(choice.len()).unwrap_or(u64::MAX) >= poll.content.max_selections {
        return None;
    }
    let toggled = answers
        .iter()
        .filter(|known| is_chosen(&known.id) || known.id == answer);
    Some(toggled.map(|known| known.id.clone()).collect())
}

/// Voters per answer id, by the latest response of each sender that came
/// no later than `end_time`.
fn count_votes(
    poll: &UnstablePollStartContentBlock,
    relations: &PollRelations,
    end_time: Option<MilliSecondsSinceUnixEpoch>,
) -> HashMap<String, Vec<String>> {
    let mut latest = HashMap::<&UserId, &PollResponse>::new();
    let in_time = relations
        .responses
        .iter()
        .filter(|response| end_time.is_none_or(|end| response.timestamp <= end));
    for response in in_time {
        let earlier = latest.get(&*response.sender);
        if earlier.is_none_or(|earlier| earlier.timestamp <= response.timestamp) {
            latest.insert(&response.sender, response);
        }
    }
    if let Some(pending) = &relations.own_vote_pending
        && end_time.is_none()
    {
        latest.insert(&pending.sender, pending);
    }
    let mut votes = poll
        .answers
        .iter()
        .map(|answer| (answer.id.as_str(), BTreeSet::new()))
        .collect::<HashMap<_, _>>();
    for (sender, response) in latest {
        for answer in counted_answers(poll, &response.answers) {
            if let Some(voters) = votes.get_mut(answer) {
                voters.insert(sender.as_str());
            }
        }
    }
    votes
        .into_iter()
        .map(|(answer, voters)| {
            (
                answer.to_owned(),
                voters.into_iter().map(str::to_owned).collect(),
            )
        })
        .collect()
}

/// What of `answers` counts: nothing if any is unknown, and of the rest the
/// first `max_selections` different ones.
fn counted_answers<'a>(
    poll: &UnstablePollStartContentBlock,
    answers: &'a [String],
) -> Vec<&'a str> {
    let is_known = |answer: &String| poll.answers.iter().any(|known| known.id == *answer);
    if !answers.iter().all(is_known) {
        return Vec::new();
    }
    let max_selections = usize::try_from(u64::from(poll.max_selections)).unwrap_or(usize::MAX);
    let mut counted = Vec::new();
    for answer in answers {
        if counted.len() == max_selections {
            break;
        }
        if !counted.contains(&answer.as_str()) {
            counted.push(answer.as_str());
        }
    }
    counted
}

#[cfg(test)]
mod tests {
    use super::{
        PollEdit, PollRelations, PollResponse, choice_after_tapping, may_end_poll, resolve_poll,
    };
    use ruma::{
        MilliSecondsSinceUnixEpoch, UInt, UserId,
        events::{
            poll::unstable_start::{
                UnstablePollAnswer, UnstablePollAnswers, UnstablePollStartContentBlock,
            },
            room::power_levels::{
                RoomPowerLevels, RoomPowerLevelsEventContent, RoomPowerLevelsSource,
            },
        },
        room_version_rules::AuthorizationRules,
        user_id,
    };
    use std::collections::BTreeSet;

    fn ts(millis: u32) -> MilliSecondsSinceUnixEpoch {
        MilliSecondsSinceUnixEpoch(UInt::from(millis))
    }

    fn poll(question: &str) -> UnstablePollStartContentBlock {
        let answers = vec![
            UnstablePollAnswer::new("yes".to_owned(), "Yes".to_owned()),
            UnstablePollAnswer::new("no".to_owned(), "No".to_owned()),
        ];
        match UnstablePollAnswers::try_from(answers) {
            Ok(answers) => UnstablePollStartContentBlock::new(question.to_owned(), answers),
            Err(error) => panic!("two answers make a poll: {error}"),
        }
    }

    fn vote(sender: &UserId, timestamp: u32, answer: &str) -> PollResponse {
        PollResponse {
            sender: sender.to_owned(),
            timestamp: ts(timestamp),
            answers: vec![answer.to_owned()],
        }
    }

    fn choice(sender: &UserId, timestamp: u32, answers: &[&str]) -> PollResponse {
        PollResponse {
            sender: sender.to_owned(),
            timestamp: ts(timestamp),
            answers: answers.iter().map(|answer| (*answer).to_owned()).collect(),
        }
    }

    fn multiple_choice(max_selections: u32) -> UnstablePollStartContentBlock {
        let answers = ["a", "b", "c", "d"]
            .into_iter()
            .map(|id| UnstablePollAnswer::new(id.to_owned(), id.to_uppercase()))
            .collect::<Vec<_>>();
        let Ok(answers) = UnstablePollAnswers::try_from(answers) else {
            panic!("four answers make a poll");
        };
        let mut poll = UnstablePollStartContentBlock::new("q".to_owned(), answers);
        poll.max_selections = UInt::from(max_selections);
        poll
    }

    fn chosen_by(resolved: &super::ResolvedPoll, voter: &UserId) -> Vec<String> {
        let mut chosen = resolved
            .votes
            .iter()
            .filter(|(_, voters)| voters.iter().any(|known| known == voter.as_str()))
            .map(|(answer, _)| answer.clone())
            .collect::<Vec<_>>();
        chosen.sort();
        chosen
    }

    fn voters(resolved: &super::ResolvedPoll, answer: &str) -> usize {
        resolved.votes.get(answer).map_or(0, Vec::len)
    }

    fn power_levels(users: &[(&UserId, i64)]) -> RoomPowerLevels {
        let rules = AuthorizationRules::V1;
        let mut content = RoomPowerLevelsEventContent::new(&rules);
        for (user, level) in users {
            let Ok(level) = (*level).try_into() else {
                panic!("the level fits");
            };
            content.users.insert((*user).to_owned(), level);
        }
        RoomPowerLevels::new(
            RoomPowerLevelsSource::Original(content),
            &rules,
            BTreeSet::new(),
        )
    }

    #[test]
    fn the_creator_and_those_who_may_redact_others_may_end() {
        let creator = user_id!("@creator:localhost");
        let moderator = user_id!("@moderator:localhost");
        let member = user_id!("@member:localhost");
        let levels = power_levels(&[(moderator, 50)]);

        assert!(may_end_poll(creator, creator, None));
        assert!(may_end_poll(moderator, creator, Some(&levels)));
        assert!(!may_end_poll(member, creator, Some(&levels)));
        assert!(!may_end_poll(moderator, creator, None));
    }

    #[test]
    fn the_earliest_end_closes_the_poll_and_later_votes_do_not_count() {
        let alice = user_id!("@alice:localhost");
        let bob = user_id!("@bob:localhost");
        let resolved = resolve_poll(
            &poll("q"),
            &PollRelations {
                end_times: vec![ts(20), ts(10)],
                responses: vec![vote(alice, 5, "yes"), vote(bob, 15, "yes")],
                ..PollRelations::default()
            },
        );
        assert!(resolved.is_closed);
        assert_eq!(voters(&resolved, "yes"), 1);
    }

    #[test]
    fn a_pending_own_end_closes_the_poll_with_every_vote_at_hand() {
        let alice = user_id!("@alice:localhost");
        let resolved = resolve_poll(
            &poll("q"),
            &PollRelations {
                own_end_pending: true,
                responses: vec![vote(alice, 5, "yes")],
                ..PollRelations::default()
            },
        );
        assert!(resolved.is_closed);
        assert_eq!(voters(&resolved, "yes"), 1);
    }

    #[test]
    fn a_voter_counts_with_their_last_vote() {
        let alice = user_id!("@alice:localhost");
        let resolved = resolve_poll(
            &poll("q"),
            &PollRelations {
                responses: vec![vote(alice, 5, "yes"), vote(alice, 6, "no")],
                ..PollRelations::default()
            },
        );
        assert_eq!(voters(&resolved, "yes"), 0);
        assert_eq!(voters(&resolved, "no"), 1);
    }

    #[test]
    fn the_latest_edit_before_the_end_is_what_the_poll_asks() {
        let resolved = resolve_poll(
            &poll("original"),
            &PollRelations {
                end_times: vec![ts(10)],
                edits: vec![
                    PollEdit {
                        timestamp: ts(5),
                        poll: poll("first"),
                    },
                    PollEdit {
                        timestamp: ts(9),
                        poll: poll("second"),
                    },
                    PollEdit {
                        timestamp: ts(11),
                        poll: poll("too late"),
                    },
                ],
                ..PollRelations::default()
            },
        );
        assert_eq!(resolved.content.question, "second");
        assert!(resolved.content.is_edited);
    }

    #[test]
    fn an_edit_at_the_very_end_is_too_late() {
        let resolved = resolve_poll(
            &poll("original"),
            &PollRelations {
                end_times: vec![ts(10)],
                edits: vec![PollEdit {
                    timestamp: ts(10),
                    poll: poll("too late"),
                }],
                ..PollRelations::default()
            },
        );
        assert_eq!(resolved.content.question, "original");
        assert!(!resolved.content.is_edited);
    }

    #[test]
    fn of_two_votes_in_the_same_millisecond_the_later_one_counts() {
        let alice = user_id!("@alice:localhost");
        let resolved = resolve_poll(
            &multiple_choice(3),
            &PollRelations {
                responses: vec![choice(alice, 5, &["a"]), choice(alice, 5, &["a", "b"])],
                ..PollRelations::default()
            },
        );
        assert_eq!(chosen_by(&resolved, alice), ["a", "b"]);
    }

    #[test]
    fn a_later_vote_counts_whatever_order_it_arrives_in() {
        let alice = user_id!("@alice:localhost");
        let resolved = resolve_poll(
            &multiple_choice(3),
            &PollRelations {
                responses: vec![choice(alice, 9, &["b", "c"]), choice(alice, 5, &["a"])],
                ..PollRelations::default()
            },
        );
        assert_eq!(chosen_by(&resolved, alice), ["b", "c"]);
    }

    #[test]
    fn a_vote_being_sent_outranks_every_vote_of_its_sender_at_hand() {
        let me = user_id!("@me:localhost");
        let bob = user_id!("@bob:localhost");
        let resolved = resolve_poll(
            &multiple_choice(3),
            &PollRelations {
                responses: vec![choice(me, 50, &["a"]), choice(bob, 60, &["d"])],
                own_vote_pending: Some(choice(me, 10, &["a", "b"])),
                ..PollRelations::default()
            },
        );
        assert_eq!(chosen_by(&resolved, me), ["a", "b"]);
        assert_eq!(chosen_by(&resolved, bob), ["d"]);
    }

    #[test]
    fn taking_back_every_answer_while_sending_leaves_no_vote() {
        let me = user_id!("@me:localhost");
        let resolved = resolve_poll(
            &multiple_choice(3),
            &PollRelations {
                responses: vec![choice(me, 50, &["a", "b"])],
                own_vote_pending: Some(choice(me, 10, &[])),
                ..PollRelations::default()
            },
        );
        assert!(chosen_by(&resolved, me).is_empty());
    }

    #[test]
    fn a_vote_being_sent_comes_too_late_for_an_end_at_hand() {
        let me = user_id!("@me:localhost");
        let resolved = resolve_poll(
            &multiple_choice(3),
            &PollRelations {
                end_times: vec![ts(100)],
                responses: vec![choice(me, 50, &["a"])],
                own_vote_pending: Some(choice(me, 10, &["b"])),
                ..PollRelations::default()
            },
        );
        assert_eq!(chosen_by(&resolved, me), ["a"]);
    }

    #[test]
    fn a_vote_naming_an_unknown_answer_is_spoiled_and_replaces_the_earlier_one() {
        let alice = user_id!("@alice:localhost");
        let resolved = resolve_poll(
            &multiple_choice(3),
            &PollRelations {
                responses: vec![choice(alice, 5, &["a"]), choice(alice, 6, &["b", "zzz"])],
                ..PollRelations::default()
            },
        );
        assert!(chosen_by(&resolved, alice).is_empty());
    }

    #[test]
    fn only_the_first_answers_up_to_the_limit_count_and_each_once() {
        let alice = user_id!("@alice:localhost");
        let bob = user_id!("@bob:localhost");
        let resolved = resolve_poll(
            &multiple_choice(2),
            &PollRelations {
                responses: vec![
                    choice(alice, 5, &["c", "a", "b", "d"]),
                    choice(bob, 6, &["d", "d", "b"]),
                ],
                ..PollRelations::default()
            },
        );
        assert_eq!(chosen_by(&resolved, alice), ["a", "c"]);
        assert_eq!(chosen_by(&resolved, bob), ["b", "d"]);
    }

    #[test]
    fn a_vote_counts_up_to_the_millisecond_of_the_end() {
        let alice = user_id!("@alice:localhost");
        let bob = user_id!("@bob:localhost");
        let resolved = resolve_poll(
            &multiple_choice(3),
            &PollRelations {
                end_times: vec![ts(100)],
                responses: vec![choice(alice, 100, &["a"]), choice(bob, 101, &["b"])],
                ..PollRelations::default()
            },
        );
        assert_eq!(chosen_by(&resolved, alice), ["a"]);
        assert!(chosen_by(&resolved, bob).is_empty());
    }

    #[test]
    fn a_vote_queued_before_ending_counts_in_the_ended_poll() {
        let me = user_id!("@me:localhost");
        let resolved = resolve_poll(
            &multiple_choice(3),
            &PollRelations {
                responses: vec![choice(me, 50, &["a"])],
                own_vote_pending: Some(choice(me, 10, &["b", "c"])),
                own_end_pending: true,
                ..PollRelations::default()
            },
        );
        assert!(resolved.is_closed);
        assert_eq!(chosen_by(&resolved, me), ["b", "c"]);
    }

    #[test]
    fn tapping_an_answer_of_a_single_choice_poll_takes_it_instead() {
        let me = user_id!("@me:localhost");
        let resolved = resolve_poll(
            &multiple_choice(1),
            &PollRelations {
                responses: vec![choice(me, 5, &["b"])],
                ..PollRelations::default()
            },
        );
        assert_eq!(
            choice_after_tapping(&resolved, me, "c"),
            Some(vec!["c".to_owned()])
        );
        assert_eq!(
            choice_after_tapping(&resolved, me, "b"),
            Some(vec!["b".to_owned()])
        );
        assert_eq!(choice_after_tapping(&resolved, me, "zzz"), None);
    }

    #[test]
    fn tapping_an_answer_of_a_multiple_choice_poll_toggles_it_up_to_the_limit() {
        let me = user_id!("@me:localhost");
        let bob = user_id!("@bob:localhost");
        let resolved = resolve_poll(
            &multiple_choice(2),
            &PollRelations {
                responses: vec![choice(me, 5, &["c"]), choice(bob, 6, &["a", "b"])],
                ..PollRelations::default()
            },
        );
        let owned = |ids: &[&str]| Some(ids.iter().map(|id| (*id).to_owned()).collect::<Vec<_>>());
        assert_eq!(choice_after_tapping(&resolved, me, "a"), owned(&["a", "c"]));
        assert_eq!(choice_after_tapping(&resolved, me, "c"), owned(&[]));

        let full = resolve_poll(
            &multiple_choice(2),
            &PollRelations {
                own_vote_pending: Some(choice(me, 1, &["d", "b"])),
                ..PollRelations::default()
            },
        );
        assert_eq!(choice_after_tapping(&full, me, "a"), None);
        assert_eq!(choice_after_tapping(&full, me, "d"), owned(&["b"]));
    }
}
