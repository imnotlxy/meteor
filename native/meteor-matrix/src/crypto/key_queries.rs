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

use ruma::{OwnedUserId, api::client::keys::get_keys::v3::Response};
use std::{borrow::Cow, collections::HashMap};

/// When the server was asked, as far as the keys queries of this process go:
/// each attempt to send one gets its own, retries included.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(super) struct Asked(u64);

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
    /// of: the keys of a user, and a server being unreachable. The keys of a
    /// user stay with a server unreachable since, as only the user's own
    /// answers tell of what they are. The machine leaves a user it was
    /// tracking to be asked about again when its answer is left out.
    pub(super) fn current<'a>(&self, asked: Asked, response: &'a Response) -> Cow<'a, Response> {
        let newer = |taken_in: Option<&Asked>| taken_in.is_some_and(|taken_in| *taken_in > asked);
        let user_outdated = |user: &OwnedUserId| newer(self.users.get(user));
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

    /// Records what [`Self::current`] left of an answer as taken in.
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
