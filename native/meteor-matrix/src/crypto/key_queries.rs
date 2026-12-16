//! Keeps an answer to a keys query from undoing a newer one.
//!
//! The machine takes the devices an answer lists for a user to be all there
//! are and drops any other it knows of, whatever the answer is to: a query
//! asked before a device signed in can come back after one asked since, and
//! would make the device unknown again, with what it sends passed over and
//! room keys kept from it. A server an answer names as unreachable is left
//! out of queries for a while, which an answer from before it was reached
//! again would bring back. Several parts of this process ask about the same
//! users, each as soon as it needs to, so answers are put in order here
//! rather than the questions: none waits for another to be answered.
//!
//! Other processes of the account, such as the one that shows a push, ask
//! too, and
//! take their answers in under the lease. When they ask is not known here,
//! only what they took in, which the store keeps: an answer is taken to be
//! older than whatever another process took in about a user after it was
//! asked, as it may be. Such a user is asked about again, so what turns out
//! to have been the newer answer is not missed for good. Knowing when the
//! others ask would take writing to the store without the lease. Which
//! servers are unreachable each machine keeps in memory, so that order stays
//! within the process.

use matrix_sdk_crypto::store::CryptoStoreError;
use meteor_crypto_store::OlmStore;
use ruma::{OwnedUserId, UserId, api::client::keys::get_keys::v3::Response};
use serde::{Deserialize, Serialize};
use std::{
    borrow::Cow,
    collections::{BTreeSet, HashMap},
};

/// How many answers the processes of the account took in, for those they
/// were asked before to be told by.
const TAKEN_IN: &str = "meteor.keys_queries.taken_in";

fn user_key(user: &UserId) -> String {
    format!("meteor.keys_queries.user.{user}")
}

/// When the server was asked, as far as the keys queries of this process go:
/// each attempt to send one gets its own, retries included.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(super) struct Asked(u64);

/// A count of the answers the processes of the account took in, which only
/// goes up.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub(super) struct TakenIn(u64);

/// Which process took in the last answer about a user, and when.
#[derive(Serialize, Deserialize)]
struct UserTakenIn {
    at: TakenIn,
    by: String,
}

/// The answers the processes of the account took in so far. Read without
/// the lease, right before asking: one taken in meanwhile only counts as
/// after the question, which it may be.
pub(super) async fn taken_in_so_far(store: &OlmStore) -> Result<TakenIn, CryptoStoreError> {
    let stored = store.custom_values(vec![TAKEN_IN.to_owned()]).await?;
    let Some(Some(bytes)) = stored.into_iter().next() else {
        return Ok(TakenIn::default());
    };
    Ok(serde_json::from_slice(&bytes)?)
}

/// Those of `users` that a process other than `process` took in an answer
/// about after `seen`, to be read under the lease.
pub(super) async fn taken_in_elsewhere<'a>(
    store: &OlmStore,
    process: &str,
    seen: TakenIn,
    users: impl Iterator<Item = &'a OwnedUserId>,
) -> Result<BTreeSet<OwnedUserId>, CryptoStoreError> {
    let users: Vec<OwnedUserId> = users.cloned().collect();
    let keys = users.iter().map(|user| user_key(user)).collect();
    let stored = store.custom_values(keys).await?;
    let mut elsewhere = BTreeSet::new();
    for (user, stored) in users.into_iter().zip(stored) {
        let Some(bytes) = stored else { continue };
        let taken_in: UserTakenIn = serde_json::from_slice(&bytes)?;
        if taken_in.by != process && taken_in.at > seen {
            elsewhere.insert(user);
        }
    }
    Ok(elsewhere)
}

/// Records `process` as having taken in an answer about `users` now, under
/// the lease and before the machine takes it in: should the machine fail
/// to, the others ask about those users again for nothing, rather than take
/// in what is older.
pub(super) async fn record_taken_in<'a>(
    store: &OlmStore,
    process: &str,
    users: impl Iterator<Item = &'a OwnedUserId>,
) -> Result<(), CryptoStoreError> {
    let mut users = users.peekable();
    if users.peek().is_none() {
        return Ok(());
    }
    let TakenIn(before) = taken_in_so_far(store).await?;
    let at = TakenIn(before + 1);
    let by = process.to_owned();
    let mut values = vec![(TAKEN_IN.to_owned(), serde_json::to_vec(&at)?)];
    for user in users {
        let taken_in = UserTakenIn { at, by: by.clone() };
        values.push((user_key(user), serde_json::to_vec(&taken_in)?));
    }
    Ok(store.set_custom_values(values).await?)
}

/// The order of the keys queries of a process, and of the answers it took in.
#[derive(Default)]
pub(super) struct KeyQueries {
    asked: u64,
    users: HashMap<OwnedUserId, Asked>,
    /// Whether a server answered or not, which the users of an answer that
    /// reached it tell as well as the servers it names as unreachable.
    servers: HashMap<String, Asked>,
}

impl KeyQueries {
    /// To be called right before the query goes out.
    pub(super) fn ask(&mut self) -> Asked {
        self.asked += 1;
        Asked(self.asked)
    }

    /// `response` without what answers asked later and taken in already told
    /// of: the keys of a user, and a server being unreachable, and without
    /// the users of `elsewhere`, whose keys another process took in since.
    /// The keys of a user stay with a server unreachable since, as only the
    /// user's own answers tell of what they are. The machine leaves a user it
    /// was tracking to be asked about again when its answer is left out.
    pub(super) fn current<'a>(
        &self,
        asked: Asked,
        response: &'a Response,
        elsewhere: &BTreeSet<OwnedUserId>,
    ) -> Cow<'a, Response> {
        let newer = |taken_in: Option<&Asked>| taken_in.is_some_and(|taken_in| *taken_in > asked);
        let user_outdated =
            |user: &OwnedUserId| newer(self.users.get(user)) || elsewhere.contains(user);
        let server_outdated = |server: &String| newer(self.servers.get(server));
        let outdated = response.device_keys.keys().any(user_outdated)
            || response.failures.keys().any(server_outdated);
        if !outdated {
            return Cow::Borrowed(response);
        }
        let mut response = response.clone();
        response.device_keys.retain(|user, _| !user_outdated(user));
        response.master_keys.retain(|user, _| !user_outdated(user));
        response
            .self_signing_keys
            .retain(|user, _| !user_outdated(user));
        response
            .user_signing_keys
            .retain(|user, _| !user_outdated(user));
        response
            .failures
            .retain(|server, _| !server_outdated(server));
        Cow::Owned(response)
    }

    /// Records what [`Self::current`] left of an answer as taken in, before
    /// it is: should the machine fail to, it is no reason to take in what
    /// was asked earlier.
    pub(super) fn taken_in(&mut self, asked: Asked, response: &Response) {
        for user in response.device_keys.keys() {
            self.users.insert(user.clone(), asked);
        }
        let reached = response
            .device_keys
            .keys()
            .map(|user| user.server_name().as_str());
        let unreachable = response.failures.keys().map(String::as_str);
        for server in reached.chain(unreachable) {
            let taken_in = self.servers.entry(server.to_owned()).or_insert(asked);
            *taken_in = (*taken_in).max(asked);
        }
    }
}
