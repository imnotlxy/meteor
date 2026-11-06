//! The account data encryption keeps on the server. It is read from the
//! server rather than from what sync stored: what this device just wrote may
//! not have come back yet, and secret storage is too important to act on a
//! stale copy.

use meteor_net::{Net, NetError};
use ruma::{
    OwnedUserId,
    api::{
        client::config::{get_global_account_data, set_global_account_data},
        error::ErrorKind,
    },
    events::{AnyGlobalAccountDataEventContent, GlobalAccountDataEventType},
    serde::Raw,
};
use serde::Serialize;

pub(super) const KEY_BACKUP: &str = "m.key_backup";
pub(super) const BACKUP_DISABLED: &str = "m.org.matrix.custom.backup_disabled";

/// The global account data of the signed-in user.
#[derive(Clone)]
pub(super) struct AccountData {
    pub(super) net: Net,
    pub(super) user_id: OwnedUserId,
}

impl AccountData {
    pub(super) async fn fetch(
        &self,
        event_type: GlobalAccountDataEventType,
    ) -> Result<Option<Raw<AnyGlobalAccountDataEventContent>>, NetError> {
        let request = get_global_account_data::v3::Request::new(self.user_id.clone(), event_type);
        match self.net.send(request).await {
            Ok(response) => Ok(Some(response.account_data)),
            Err(error) if error.api_kind() == Some(&ErrorKind::NotFound) => Ok(None),
            Err(error) => Err(error),
        }
    }

    pub(super) async fn set(
        &self,
        event_type: GlobalAccountDataEventType,
        content: &impl Serialize,
    ) -> Result<(), SetError> {
        let raw = serde_json::value::to_raw_value(content)?;
        let request = set_global_account_data::v3::Request::new_raw(
            self.user_id.clone(),
            event_type,
            Raw::from_json(raw),
        );
        self.net.send(request).await?;
        Ok(())
    }
}

#[derive(Debug, thiserror::Error)]
pub(super) enum SetError {
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Net(#[from] NetError),
}
