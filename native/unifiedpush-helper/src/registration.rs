//! The registration the app keeps in `unifiedpush.json` of its data directory
//! (`LinuxUnifiedPushConnector` in `packages/meteor_unifiedpush`): which
//! distributor, the token it knows the app by, and the endpoint it gave. The
//! helper checks the token of each call against it, and keeps what the
//! distributor says while the app is not running for the app to act on when
//! it next starts.

use serde::{Deserialize, Serialize};
use std::{fs, io, path::Path};

pub const FILE: &str = "unifiedpush.json";

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
pub struct Registration {
    pub distributor: Option<String>,
    pub token: Option<String>,
    pub endpoint: Option<String>,
    /// The distributor ended the registration: the app waits for the user to
    /// choose a distributor again rather than registering on its own.
    #[serde(default)]
    pub ended: bool,
}

impl Registration {
    /// Missing or unreadable is no registration: no call has a token then.
    pub fn load(data_dir: &Path) -> Self {
        fs::read(data_dir.join(FILE))
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default()
    }

    /// Replaces the file in one step, as the app does, so that neither ever
    /// reads half of it.
    pub fn save(&self, data_dir: &Path) -> io::Result<()> {
        let json = serde_json::to_vec(self).map_err(io::Error::other)?;
        let temp = data_dir.join(format!("{FILE}.{}.tmp", std::process::id()));
        fs::write(&temp, json)?;
        fs::rename(&temp, data_dir.join(FILE)).inspect_err(|_| {
            let _ = fs::remove_file(&temp);
        })
    }

    pub fn knows(&self, token: &str) -> bool {
        self.token.as_deref() == Some(token)
    }

    /// The distributor moved the registration to `endpoint`.
    pub fn with_endpoint(self, endpoint: String) -> Self {
        Self {
            endpoint: Some(endpoint),
            ..self
        }
    }

    /// The distributor ended the registration.
    pub fn ended(self) -> Self {
        Self {
            distributor: None,
            token: None,
            endpoint: None,
            ended: true,
        }
    }
}
