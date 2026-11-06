//! The lines of the protocol, as this build spells them.

pub use meteor_dto::{
    CommandEnvelope, EventEnvelope, PROTOCOL_VERSION, ResponseEnvelope, ResponseError,
    ResponseOutcome,
};

pub fn account_name(account: &meteor_dto::AccountId) -> String {
    account.as_str().to_owned()
}

pub fn account_id(name: String) -> meteor_dto::AccountId {
    meteor_dto::AccountId::new(name)
}
