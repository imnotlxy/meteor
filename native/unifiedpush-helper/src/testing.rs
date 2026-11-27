//! A session bus of a test's own, with the activation of [`bus::SERVICE`]
//! held back until the test lets it go, so that calls to the name queue up
//! the way they do while the bus starts the helper.

use meteor_net::testing::{ScratchDir, Streams, scratch_dir, spawn};
use std::{
    fs::{self, File},
    io::{BufRead, BufReader},
    process::{Child, Command},
};
use zbus::{Connection, connection::Builder};

pub struct TestBus {
    daemon: Child,
    pub address: String,
    /// Held while the test runs: the bus's attempt to start the service
    /// waits on it, and with it, every call to the name.
    _activation_hold: File,
    _dir: ScratchDir,
}

impl TestBus {
    pub fn start(name: &str) -> Self {
        let dir = scratch_dir(name);
        let services = dir.join("services");
        let lock = dir.join("activation.lock");
        let config = dir.join("bus.conf");
        let created = fs::create_dir_all(&services)
            .and_then(|()| File::create(&lock))
            .and_then(|_| {
                fs::write(
                    services.join(format!("{}.service", crate::bus::SERVICE)),
                    format!(
                        "[D-BUS Service]\nName={}\nExec=/usr/bin/flock {} /bin/true\n",
                        crate::bus::SERVICE,
                        lock.display()
                    ),
                )
            })
            .and_then(|()| {
                fs::write(
                    &config,
                    format!(
                        r#"<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:tmpdir=/tmp</listen>
  <servicedir>{}</servicedir>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
"#,
                        services.display()
                    ),
                )
            });
        if let Err(error) = created {
            panic!("no bus configuration: {error}");
        }
        let activation_hold = match File::open(&lock) {
            Ok(file) => file,
            Err(error) => panic!("no lock: {error}"),
        };
        if let Err(error) = activation_hold.lock() {
            panic!("the activation lock was not taken: {error}");
        }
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
        Self {
            daemon,
            address: address.trim().to_owned(),
            _activation_hold: activation_hold,
            _dir: dir,
        }
    }

    pub async fn connect(&self) -> Connection {
        match Builder::address(self.address.as_str()).build().await {
            Ok(connection) => connection,
            Err(error) => panic!("no connection to the test bus: {error}"),
        }
    }
}

impl Drop for TestBus {
    fn drop(&mut self) {
        let _ = self.daemon.kill();
        let _ = self.daemon.wait();
    }
}
