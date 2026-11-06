//! Stdout of the process: one thread owns the pipe, everything else hands
//! lines to a queue without ever blocking. See "Flow control" in `PROTOCOL.md`.

use futures_util::future::BoxFuture;
use std::collections::VecDeque;
use std::io::Write;
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::thread::JoinHandle;
use tokio::sync::watch;

/// Lines waiting for the client before the process stops taking on work.
pub const QUEUE_LIMIT: usize = 4096;

/// The queue of lines on their way to stdout.
pub struct Output {
    state: Mutex<State>,
    line_added: Condvar,
    limit: usize,
    has_room: watch::Sender<bool>,
}

#[derive(Default)]
struct State {
    lines: VecDeque<String>,
    finished: bool,
}

impl Output {
    pub fn new(limit: usize) -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::default(),
            line_added: Condvar::new(),
            limit,
            has_room: watch::Sender::new(true),
        })
    }

    /// Never blocks and never fails; lines after [`Output::finish`] are gone,
    /// because nothing may follow the last one.
    pub fn push(&self, line: String) {
        let mut state = self.lock();
        if state.finished {
            return;
        }
        state.lines.push_back(line);
        self.publish_room(&state);
        self.line_added.notify_one();
    }

    /// Queues `last`, if any, as the final line.
    pub fn finish(&self, last: Option<String>) {
        let mut state = self.lock();
        if state.finished {
            return;
        }
        state.lines.extend(last);
        state.finished = true;
        self.line_added.notify_one();
    }

    /// Resolves once the queue is below its limit.
    pub fn room(self: &Arc<Self>) -> BoxFuture<'static, ()> {
        let mut has_room = self.has_room.subscribe();
        Box::pin(async move {
            // The sender lives as long as `self`, which the process keeps
            // until it exits.
            let _ = has_room.wait_for(|room| *room).await;
        })
    }

    /// Writes lines until [`Output::finish`] and the end of the queue, or
    /// until the client is gone, which it reports with `on_client_gone`.
    pub fn start_writer(
        self: &Arc<Self>,
        mut pipe: impl Write + Send + 'static,
        on_client_gone: impl FnOnce() + Send + 'static,
    ) -> std::io::Result<JoinHandle<()>> {
        let output = self.clone();
        std::thread::Builder::new()
            .name("headless-stdout".to_owned())
            .spawn(move || {
                while let Some(line) = output.next_line() {
                    if write_line(&mut pipe, &line).is_err() {
                        output.finish(None);
                        on_client_gone();
                        return;
                    }
                }
            })
    }

    fn next_line(&self) -> Option<String> {
        let mut state = self.lock();
        loop {
            if let Some(line) = state.lines.pop_front() {
                self.publish_room(&state);
                return Some(line);
            }
            if state.finished {
                return None;
            }
            state = self
                .line_added
                .wait(state)
                .unwrap_or_else(PoisonError::into_inner);
        }
    }

    fn publish_room(&self, state: &State) {
        let room = state.lines.len() < self.limit;
        self.has_room.send_if_modified(|has_room| {
            let changed = *has_room != room;
            *has_room = room;
            changed
        });
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

fn write_line(pipe: &mut impl Write, line: &str) -> std::io::Result<()> {
    pipe.write_all(line.as_bytes())?;
    pipe.write_all(b"\n")?;
    pipe.flush()
}

#[cfg(test)]
mod tests {
    use super::Output;
    use futures_util::FutureExt;
    use std::io::{self, Write};
    use std::sync::mpsc;
    use std::sync::{Arc, Mutex, PoisonError};

    /// A pipe that takes a write only when the test says so.
    struct GatedPipe {
        written: Arc<Mutex<Vec<u8>>>,
        go: mpsc::Receiver<()>,
    }

    impl Write for GatedPipe {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            if bytes != b"\n" {
                self.go
                    .recv()
                    .map_err(|_| io::Error::from(io::ErrorKind::BrokenPipe))?;
            }
            let mut written = self.written.lock().unwrap_or_else(PoisonError::into_inner);
            written.extend_from_slice(bytes);
            Ok(bytes.len())
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    struct BrokenPipe;

    impl Write for BrokenPipe {
        fn write(&mut self, _: &[u8]) -> io::Result<usize> {
            Err(io::Error::from(io::ErrorKind::BrokenPipe))
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    #[tokio::test]
    async fn a_full_queue_closes_the_gate_until_the_client_reads() {
        let output = Output::new(2);
        let written = Arc::new(Mutex::default());
        let (go, gate) = mpsc::channel();
        let pipe = GatedPipe {
            written: Arc::clone(&written),
            go: gate,
        };
        output.push("one".to_owned());
        output.push("two".to_owned());
        assert!(output.room().now_or_never().is_none());

        let writer = output.start_writer(pipe, || {});
        let room = output.room();
        assert!(go.send(()).is_ok());
        room.await;

        assert!(go.send(()).is_ok());
        output.finish(None);
        assert!(writer.is_ok_and(|writer| writer.join().is_ok()));
        let written = written.lock().unwrap_or_else(PoisonError::into_inner);
        assert_eq!(written.as_slice(), b"one\ntwo\n");
    }

    #[test]
    fn handing_over_a_line_never_waits_for_a_full_queue() {
        let output = Output::new(1);
        for line in 0..100 {
            output.push(line.to_string());
        }
        assert_eq!(output.lock().lines.len(), 100);
    }

    #[test]
    fn nothing_follows_the_last_line() {
        let output = Output::new(8);
        output.push("event".to_owned());
        output.finish(Some("last".to_owned()));
        output.push("late".to_owned());
        output.finish(Some("later".to_owned()));
        let lines: Vec<_> = output.lock().lines.iter().cloned().collect();
        assert_eq!(lines, ["event", "last"]);
    }

    #[test]
    fn a_client_that_is_gone_is_reported_and_stops_the_queue() {
        let output = Output::new(8);
        let (gone, client_gone) = mpsc::channel();
        output.push("line".to_owned());
        let writer = output.start_writer(BrokenPipe, move || {
            let _ = gone.send(());
        });
        assert!(writer.is_ok_and(|writer| writer.join().is_ok()));
        assert!(client_gone.recv().is_ok());
        output.push("late".to_owned());
        assert!(output.lock().lines.is_empty());
    }
}
