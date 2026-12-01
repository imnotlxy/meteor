use meteor_net::testing::{ScratchDir, Streams, scratch_dir, spawn};
use std::{
    fs::{self, File},
    io::{BufRead, BufReader},
    process::{Child, Command},
};
use zbus::{Connection, connection::Builder};

use crate::Bus;

/// A `dbus-daemon` of the test's own, gone with the test.
pub struct TestBus {
    daemon: Option<Child>,
    pub address: String,
    config: std::path::PathBuf,
    /// Held while the test runs: the bus's attempt to start a held service
    /// waits on it, and with it, every call to the name.
    _activation_hold: Option<File>,
    dir: ScratchDir,
}

impl TestBus {
    pub fn start(name: &str) -> Self {
        Self::start_with(name, None, false)
    }

    /// A bus at a socket of its own, which [`Self::restart`] starts again at
    /// the same address, as a session bus that restarts.
    pub fn restartable(name: &str) -> Self {
        Self::start_with(name, None, true)
    }

    /// A bus that can start `service`, but holds that back until the test is
    /// over, so that calls to the name queue up the way they do while the
    /// bus starts the helper.
    pub fn holding_activation_of(name: &str, service: &str) -> Self {
        Self::start_with(name, Some(service), false)
    }

    fn start_with(name: &str, held_service: Option<&str>, at_its_own_socket: bool) -> Self {
        let dir = scratch_dir(name);
        let services = dir.join("services");
        let lock = dir.join("activation.lock");
        let config = dir.join("bus.conf");
        let listen = match at_its_own_socket {
            true => format!("unix:path={}", dir.join("bus").display()),
            false => "unix:tmpdir=/tmp".to_owned(),
        };
        let created = fs::create_dir_all(&services)
            .and_then(|()| File::create(&lock))
            .and_then(|_| match held_service {
                Some(service) => fs::write(
                    services.join(format!("{service}.service")),
                    format!(
                        "[D-BUS Service]\nName={service}\nExec=/usr/bin/flock {} /bin/true\n",
                        lock.display()
                    ),
                ),
                None => Ok(()),
            })
            .and_then(|()| {
                fs::write(
                    &config,
                    format!(
                        r#"<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>{}</listen>
  <servicedir>{}</servicedir>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
"#,
                        listen,
                        services.display()
                    ),
                )
            });
        if let Err(error) = created {
            panic!("no bus configuration: {error}");
        }
        let activation_hold = held_service.map(|_| {
            let file = match File::open(&lock) {
                Ok(file) => file,
                Err(error) => panic!("no lock: {error}"),
            };
            if let Err(error) = file.lock() {
                panic!("the activation lock was not taken: {error}");
            }
            file
        });
        let (daemon, address) = run_daemon(&config);
        Self {
            daemon: Some(daemon),
            address,
            config,
            _activation_hold: activation_hold,
            dir,
        }
    }

    /// Starts the bus again after [`Self::stop`], at the same address for a
    /// [`Self::restartable`] one.
    pub fn restart(&mut self) {
        self.stop();
        let (daemon, address) = run_daemon(&self.config);
        self.daemon = Some(daemon);
        self.address = address;
    }

    /// How the code under test finds this bus.
    pub fn bus(&self) -> Bus {
        Bus::at(self.address.as_str())
    }

    /// A directory that goes with the bus, for what a test keeps in files.
    pub fn dir(&self) -> &std::path::Path {
        &self.dir
    }

    pub async fn connect(&self) -> Connection {
        match Builder::address(self.address.as_str()).build().await {
            Ok(connection) => connection,
            Err(error) => panic!("no connection to the test bus: {error}"),
        }
    }

    /// Takes the bus down, and every connection to it.
    pub fn stop(&mut self) {
        if let Some(mut daemon) = self.daemon.take() {
            let _ = daemon.kill();
            let _ = daemon.wait();
        }
    }
}

impl Drop for TestBus {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Returns once the bus takes connections, which it announces by printing
/// its address.
fn run_daemon(config: &std::path::Path) -> (Child, String) {
    let mut command = Command::new("dbus-daemon");
    command
        .arg(format!("--config-file={}", config.display()))
        .arg("--nofork")
        .arg("--print-address=1");
    let mut daemon = match spawn(command, Streams::piped_out()) {
        Ok(daemon) => daemon,
        Err(error) => panic!("no dbus-daemon: {error}"),
    };
    let Some(stdout) = daemon.stdout.take() else {
        panic!("no address from dbus-daemon");
    };
    let mut address = String::new();
    if BufReader::new(stdout).read_line(&mut address).is_err() || address.trim().is_empty() {
        panic!("no address from dbus-daemon");
    }
    // Without the bus's GUID, which a restarted bus does not share: the
    // address stays the one to reach it at, as a session's does.
    let address = address
        .trim()
        .split(',')
        .filter(|part| !part.starts_with("guid="))
        .collect::<Vec<_>>()
        .join(",");
    (daemon, address)
}
