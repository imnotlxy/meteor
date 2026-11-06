//! Another device of the scenario's account for `integration_test/`, which is
//! out of reach of the Dart actors: it has real encryption keys, so it can
//! verify the app and take part in key sharing. Runs a plain SDK client,
//! accepts every self-verification and confirms the emoji.
//!
//! Usage: `e2e_device <homeserver> <user id> <password> <device id>`. Reads
//! one command per line from stdin, prints `ready` when it can take the first
//! and `done` after each, and ends with stdin.

#![recursion_limit = "256"]

use std::{env, io::BufRead, time::Duration};

use futures_util::StreamExt;
use matrix_sdk::{
    Client,
    config::SyncSettings,
    encryption::{
        EncryptionSettings,
        verification::{SasState, SasVerification, VerificationRequest, VerificationRequestState},
    },
    ruma::{
        OwnedUserId, UserId,
        events::{
            key::verification::{VerificationMethod, request::ToDeviceKeyVerificationRequestEvent},
            secret::request::{RequestAction, SecretName, ToDeviceSecretRequestEvent},
        },
    },
};
use tokio::sync::watch;

type Failure = Box<dyn std::error::Error + Send + Sync>;

async fn log_in(
    homeserver: &str,
    user_id: &UserId,
    password: &str,
    device_id: &str,
) -> Result<Client, Failure> {
    let client = Client::builder()
        .homeserver_url(homeserver)
        .with_encryption_settings(EncryptionSettings {
            auto_enable_cross_signing: true,
            ..Default::default()
        })
        .build()
        .await?;
    client
        .matrix_auth()
        .login_username(user_id, password)
        .device_id(device_id)
        .send()
        .await?;
    client
        .encryption()
        .wait_for_e2ee_initialization_tasks()
        .await;
    Ok(client)
}

async fn confirm_emoji(sas: SasVerification) {
    let mut changes = sas.changes();
    while let Some(state) = changes.next().await {
        match state {
            SasState::KeysExchanged { .. } => {
                if let Err(error) = sas.confirm().await {
                    eprintln!("confirming failed: {error}");
                }
            }
            SasState::Done { .. } | SasState::Cancelled(_) => return,
            _ => {}
        }
    }
}

async fn follow(request: VerificationRequest) {
    let mut changes = request.changes();
    let mut state = Some(request.state());
    while let Some(current) = state {
        match current {
            VerificationRequestState::Ready { .. } => {
                if let Ok(Some(sas)) = request.start_sas().await {
                    tokio::spawn(confirm_emoji(sas));
                }
            }
            VerificationRequestState::Transitioned { verification, .. } => {
                if let Some(sas) = verification.sas()
                    && sas.accept().await.is_ok()
                {
                    tokio::spawn(confirm_emoji(sas));
                }
            }
            VerificationRequestState::Done | VerificationRequestState::Cancelled(_) => return,
            _ => {}
        }
        state = changes.next().await;
    }
}

async fn accept(client: Client, sender: OwnedUserId, flow_id: String) {
    let Some(request) = client
        .encryption()
        .get_verification_request(&sender, &flow_id)
        .await
    else {
        eprintln!("no verification request {flow_id}");
        return;
    };
    if let Err(error) = request
        .accept_with_methods(vec![VerificationMethod::SasV1])
        .await
    {
        eprintln!("accepting failed: {error}");
    }
    follow(request).await;
}

/// The SDK ignores verification requests from devices it has not downloaded.
async fn wait_for_other_device(client: &Client, user_id: &UserId) -> Result<(), Failure> {
    loop {
        client.encryption().request_user_identity(user_id).await?;
        let devices = client.encryption().get_user_devices(user_id).await?;
        let own = client.device_id();
        if devices
            .devices()
            .any(|device| Some(device.device_id()) != own)
        {
            return Ok(());
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

async fn run(
    client: &Client,
    user_id: &UserId,
    key_requested: &mut watch::Receiver<bool>,
    command: &str,
) -> Result<(), Failure> {
    match command {
        "wait-for-other-device" => wait_for_other_device(client, user_id).await,
        "wait-for-backup-key-request" => {
            key_requested.wait_for(|requested| *requested).await?;
            Ok(())
        }
        "create-backup" => Ok(client.encryption().backups().create().await?),
        unknown => Err(format!("unknown command {unknown}").into()),
    }
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Failure> {
    let [_, homeserver, user_id, password, device_id] = env::args()
        .collect::<Vec<_>>()
        .try_into()
        .map_err(|_| "expected: <homeserver> <user id> <password> <device id>")?;
    let user_id = UserId::parse(user_id)?;
    let client = log_in(&homeserver, &user_id, &password, &device_id).await?;

    client.add_event_handler(
        |event: ToDeviceKeyVerificationRequestEvent, client: Client| async move {
            let flow_id = event.content.transaction_id.to_string();
            tokio::spawn(accept(client, event.sender, flow_id));
        },
    );
    let (key_request, mut key_requested) = watch::channel(false);
    client.add_event_handler(move |event: ToDeviceSecretRequestEvent| {
        let key_request = key_request.clone();
        async move {
            if matches!(
                event.content.action,
                RequestAction::Request(request) if request.name == SecretName::RecoveryKey
            ) {
                key_request.send_replace(true);
            }
        }
    });
    let syncing = client.clone();
    tokio::spawn(async move {
        if let Err(error) = syncing.sync(SyncSettings::default()).await {
            eprintln!("syncing failed: {error}");
        }
    });

    let (commands, mut received) = tokio::sync::mpsc::unbounded_channel();
    std::thread::spawn(move || {
        for line in std::io::stdin().lock().lines().map_while(Result::ok) {
            if commands.send(line).is_err() {
                return;
            }
        }
    });
    println!("ready");
    while let Some(command) = received.recv().await {
        run(&client, &user_id, &mut key_requested, command.trim()).await?;
        println!("done");
    }
    Ok(())
}
