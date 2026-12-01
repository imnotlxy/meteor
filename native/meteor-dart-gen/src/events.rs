//! Writes the stream Dart hears each event on, decoded into its model.

use crate::models::{Reading, camel, doc_lines, unmodifiable};
use crate::rust::{Event, Read, Ty};
use crate::surface::Surface;
use std::fmt::Write as _;

/// The class that holds the name of every event.
const NAMES: &str = "HubEventNames";

/// The constant of [`NAMES`] that is the event's name on the wire.
fn name_constant(event: &Event) -> String {
    format!("{NAMES}.{}", camel(&event.name))
}

impl Surface {
    /// The library with the name of every event on the wire, for the
    /// streams and for what hears an event without one: nothing in `lib`
    /// writes such a name out, so none can drift from what Rust emits.
    pub fn event_names(&self) -> String {
        let mut out = String::new();
        let _ = writeln!(
            out,
            "/// The name each event has on the wire. What hears an event by its name\n/// takes it from here: a test fails on a name written out anywhere else in\n/// `lib`, which nothing would hold to what Rust emits."
        );
        let _ = writeln!(out, "abstract final class {NAMES} {{");
        for event in &self.events {
            let _ = writeln!(
                out,
                "  static const {} = '{}';",
                camel(&event.name),
                event.name
            );
        }
        out.push_str("}\n");
        out
    }

    fn stream(&self, event: &Event, uses: &mut Vec<String>) -> Read<String> {
        let name = match event.hints.value("name") {
            Some(name) => name.to_owned(),
            None => camel(&event.name),
        };
        uses.extend(event.payload.named().map(str::to_owned));
        let mut out = String::new();
        doc_lines(&mut out, &event.docs, "  ");
        if event.payload == Ty::Unit {
            let _ = writeln!(
                out,
                "  Stream<void> get {name} => _on({}, (_) {{}});",
                name_constant(event)
            );
            return Ok(out);
        }
        let ty = self.dart_type(&event.payload, Reading::Plain)?;
        let read = match &event.payload {
            Ty::Option(inner) => {
                let plain = self.decode(inner, Reading::Plain, "payload")?;
                if matches!(inner.as_ref(), Ty::Bool | Ty::Int | Ty::Text | Ty::Json)
                    || self.dart_type(inner, Reading::Plain)? == "String"
                {
                    format!("{plain}?")
                } else {
                    format!("payload == null ? null : {plain}")
                }
            }
            other => self.decode(other, Reading::Plain, "payload")?,
        };
        let read = if event.hints.has("unmodifiable") {
            unmodifiable(&read)
        } else {
            read
        };
        let _ = writeln!(
            out,
            "  Stream<{ty}> get {name} => _on({}, (payload) => {read});",
            name_constant(event)
        );
        Ok(out)
    }

    fn streams(&self, of_account: bool, uses: &mut Vec<String>) -> Read<String> {
        let mut body = String::new();
        let mut first = true;
        for event in &self.events {
            if (event.of == "AccountEvent") != of_account || event.hints.has("manual") {
                continue;
            }
            if !first {
                body.push('\n');
            }
            first = false;
            body.push_str(&self.stream(event, uses)?);
        }
        Ok(body)
    }

    /// The part of `hub.dart` with the streams of the events, and the Rust
    /// types they name.
    pub fn event_part(&self) -> Read<(String, Vec<String>)> {
        let mut uses = Vec::new();
        let mut body = String::new();
        let _ = writeln!(
            body,
            "/// The events of an account, each decoded into its model."
        );
        let _ = writeln!(body, "base mixin AccountEventsOfRust on HubEventSource {{");
        body.push_str(&self.streams(true, &mut uses)?);
        body.push_str("}\n\n");
        let _ = writeln!(
            body,
            "/// The events of the app as a whole, each decoded into its model."
        );
        let _ = writeln!(body, "base mixin AppEventsOfRust on HubEventSource {{");
        body.push_str(&self.streams(false, &mut uses)?);
        body.push_str("}\n");
        Ok((body, uses))
    }
}
