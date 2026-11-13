//! A Meteor client without a user interface, driven over the command protocol
//! in `PROTOCOL.md`.

mod lines;
mod output;
mod process;
mod signals;
mod wire;

use futures_util::future::BoxFuture;
use hub::headless::{self, Listener};
use output::{Output, QUEUE_LIMIT};
use process::{Commands, Exit, InFlight};
use std::process::ExitCode;
use std::sync::Arc;
use std::sync::mpsc;
use tokio::sync::watch;

/// Hands what Dart would be told to stdout.
struct Events(Arc<Output>);

impl Listener for Events {
    fn event(&self, name: &str, json: String, account: Option<String>) {
        if let Some(line) = lines::event(name, &json, account) {
            self.0.push(line);
        }
    }

    fn room(&self) -> BoxFuture<'static, ()> {
        self.0.room()
    }
}

fn main() -> ExitCode {
    signals::block_sigterm();
    log_crypto_to_stderr();
    let output = Output::new(QUEUE_LIMIT);
    let Some(handle) = headless::start(Arc::new(Events(output.clone()))) else {
        eprintln!("meteor-headless: the runtime did not start");
        return ExitCode::FAILURE;
    };

    let (exits, exit) = mpsc::channel();
    let client_gone = exits.clone();
    let writer = output.start_writer(std::io::stdout(), move || {
        let _ = client_gone.send(Exit {
            shutdown_command: None,
        });
    });
    let writer = match writer {
        Ok(writer) => writer,
        Err(error) => {
            eprintln!("meteor-headless: the writer did not start: {error}");
            return ExitCode::FAILURE;
        }
    };
    let terminated = exits.clone();
    signals::on_sigterm(move || {
        let _ = terminated.send(Exit {
            shutdown_command: None,
        });
    });

    let stdin_hung_up = watch::Sender::new(false);
    let hung_up = stdin_hung_up.subscribe();
    signals::on_stdin_hang_up(move || {
        stdin_hung_up.send_replace(true);
    });

    output.push(lines::ready());
    let in_flight = InFlight::new(handle.clone());
    let commands = Commands {
        output: output.clone(),
        handle: handle.clone(),
        exits,
        in_flight: in_flight.clone(),
        stdin_hung_up: hung_up,
        runner: process::runner(),
    };
    let reader = std::thread::Builder::new()
        .name("headless-stdin".to_owned())
        .spawn(move || commands.run(std::io::stdin().lock()));
    if let Err(error) = reader {
        eprintln!("meteor-headless: the reader did not start: {error}");
        return ExitCode::FAILURE;
    }

    let shutdown_command = exit.recv().ok().and_then(|exit| exit.shutdown_command);
    let abandoned = handle.block_on(in_flight.abandon());
    eprintln!("meteor-headless: abandoned {abandoned} commands");
    handle.block_on(headless::shutdown());
    output.finish(shutdown_command.map(|id| lines::response(Some(id), Ok(Default::default()))));
    if writer.join().is_err() {
        eprintln!("meteor-headless: the writer panicked");
    }
    ExitCode::SUCCESS
}

/// What the crypto machine passes over without telling the caller, such as a
/// verification request from a device it does not know, is only ever said
/// in its logs.
fn log_crypto_to_stderr() {
    use tracing_subscriber::filter::{LevelFilter, Targets};
    use tracing_subscriber::{fmt, prelude::*};
    let targets = Targets::new()
        .with_target("matrix_sdk_crypto", LevelFilter::INFO)
        .with_default(LevelFilter::WARN);
    tracing_subscriber::registry()
        .with(fmt::layer().with_writer(std::io::stderr).with_ansi(false))
        .with(targets)
        .init();
}
