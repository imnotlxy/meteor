//! Writes what Dart calls each command through: a method per command, in a
//! mixin per domain, whose parameters are the fields of the command's
//! arguments and whose result is what it answers with.

use crate::models::{Reading, camel, doc_lines, field_name, reading_of, unmodifiable};
use crate::rust::{Command, Field, Read, Ty, Unreadable};
use crate::surface::Surface;
use std::collections::BTreeMap;
use std::fmt::Write as _;

fn unreadable<T>(what: impl Into<String>) -> Read<T> {
    Err(Unreadable(what.into()))
}

fn pascal(name: &str) -> String {
    let camel = camel(name);
    let mut letters = camel.chars();
    match letters.next() {
        Some(first) => first.to_uppercase().chain(letters).collect(),
        None => String::new(),
    }
}

/// Where a command's method goes.
#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
pub enum Home {
    /// With the commands of an account, in the mixin of its domain.
    Domain(String),
    /// With those of the app as a whole, which run on no account.
    App,
    /// With those of the share extension.
    Share,
}

impl Home {
    pub fn of(command: &Command) -> Self {
        if command.is("share") {
            Home::Share
        } else if command.is("app") {
            Home::App
        } else {
            Home::Domain(command.domain.clone())
        }
    }

    pub fn mixin(&self) -> String {
        match self {
            Home::Domain(domain) => format!("{}CommandsOfRust", pascal(domain)),
            Home::App => "AppCommandsOfRust".to_owned(),
            Home::Share => "ShareCommandsOfRust".to_owned(),
        }
    }

    pub fn file(&self) -> String {
        match self {
            Home::Domain(domain) => format!("{domain}.g.dart"),
            Home::App => "app.g.dart".to_owned(),
            Home::Share => "share.g.dart".to_owned(),
        }
    }

    fn docs(&self) -> String {
        match self {
            Home::Domain(domain) => format!("The {domain} commands of an account."),
            Home::App => "The commands of the app as a whole, which run on no account.".to_owned(),
            Home::Share => "The commands of the share extension.".to_owned(),
        }
    }
}

struct Parameter<'a> {
    field: &'a Field,
    name: String,
    ty: String,
    reading: Reading,
    default: Option<String>,
}

fn hinted<'a>(command: &'a Command, list: &str, field: &str) -> Option<&'a str> {
    let entries = command.hints.list(list);
    let entry = entries.iter().find(|(name, _)| name == field)?;
    entry.1.as_deref()
}

impl Surface {
    /// What the method answers with, which a command may let be nothing.
    fn answer_type(&self, command: &Command) -> Ty {
        match &command.answer {
            Ty::Unit | Ty::Bytes | Ty::Option(_) => command.answer.clone(),
            other if command.hints.has("nullable_answer") => Ty::Option(Box::new(other.clone())),
            other => other.clone(),
        }
    }

    fn answer(&self, command: &Command, value: &str) -> Read<String> {
        let read = match &self.answer_type(command) {
            Ty::Option(inner) => {
                let plain = self.decode(inner, Reading::Plain, value)?;
                let casts = matches!(inner.as_ref(), Ty::Bool | Ty::Int | Ty::Text | Ty::Json);
                if casts {
                    format!("{plain}?")
                } else {
                    format!("{value} == null ? null : {plain}")
                }
            }
            other => self.decode(other, Reading::Plain, value)?,
        };
        Ok(if command.hints.has("unmodifiable") {
            unmodifiable(&read)
        } else {
            read
        })
    }

    fn method(&self, command: &Command, home: &Home, uses: &mut Vec<String>) -> Read<String> {
        let name = match command.hints.value("name") {
            Some(name) => name.to_owned(),
            None => camel(&command.name),
        };
        let fields = match &command.args {
            Some(args) => self.flat_fields(args)?,
            None => Vec::new(),
        };
        let owner = format!("command {}", command.name);
        for list in ["positional", "rename", "default", "omit"] {
            for (field, _) in command.hints.list(list) {
                if !fields.iter().any(|known| &known.rust == field) {
                    return unreadable(format!("{owner}: {list}({field}) names no argument"));
                }
            }
        }
        let mut parameters = Vec::new();
        let mut entries = String::new();
        for field in &fields {
            uses.extend(field.ty.named().map(str::to_owned));
            let reading = reading_of(field, &owner)?;
            let omitted = command.hints.list("omit");
            if omitted.iter().any(|(name, _)| name == &field.rust) {
                if !field.defaults_when_missing {
                    return unreadable(format!("{owner}: Rust requires {}", field.rust));
                }
                for list in ["rename", "default"] {
                    let hinted = command.hints.list(list);
                    if hinted.iter().any(|(name, _)| name == &field.rust) {
                        return unreadable(format!(
                            "{owner}: {list}({}) is of an argument it omits",
                            field.rust
                        ));
                    }
                }
                continue;
            }
            let name = match hinted(command, "rename", &field.rust) {
                Some(name) => name.to_owned(),
                None => field_name(field, &owner)?,
            };
            let encoded = self.encode(&field.ty, reading, &name)?;
            if field.hints.has("skip_if_null") {
                let _ = write!(entries, "'{}': ?{encoded}, ", field.wire);
            } else {
                let _ = write!(entries, "'{}': {encoded}, ", field.wire);
            }
            let default = hinted(command, "default", &field.rust)
                .or(field.hints.value("default"))
                .map(str::to_owned);
            parameters.push(Parameter {
                ty: self.dart_type(&field.ty, reading)?,
                field,
                name,
                reading,
                default,
            });
        }
        let positional = command.hints.list("positional");
        let mut signature = String::new();
        for (wanted, _) in positional {
            let Some(parameter) = parameters.iter().find(|one| &one.field.rust == wanted) else {
                return unreadable(format!("{owner}: positional({wanted}) is omitted"));
            };
            let _ = write!(signature, "{} {}, ", parameter.ty, parameter.name);
        }
        let mut named = String::new();
        for parameter in &parameters {
            if positional
                .iter()
                .any(|(name, _)| name == &parameter.field.rust)
            {
                continue;
            }
            let _ = parameter.reading;
            match (&parameter.default, parameter.ty.ends_with('?')) {
                (Some(default), _) => {
                    let _ = write!(named, "{} {} = {default}, ", parameter.ty, parameter.name);
                }
                (None, true) => {
                    let _ = write!(named, "{} {}, ", parameter.ty, parameter.name);
                }
                (None, false) => {
                    let _ = write!(named, "required {} {}, ", parameter.ty, parameter.name);
                }
            }
        }
        let payload = match (command.is("payload"), command.hints.value("payload")) {
            (false, None) => None,
            (true, Some(payload)) => Some(payload),
            (true, None) => {
                return unreadable(format!(
                    "{owner} takes a payload: #[dart(payload = \"name\")] names its parameter"
                ));
            }
            (false, Some(_)) => return unreadable(format!("{owner} takes no payload")),
        };
        if let Some(payload) = payload {
            match payload.strip_suffix('?') {
                Some(optional) => {
                    let _ = write!(named, "Uint8List? {optional}, ");
                }
                None => {
                    let _ = write!(named, "required Uint8List {payload}, ");
                }
            }
        }
        let cancellable = command.is("ends_with_its_page");
        if cancellable {
            named.push_str("CommandCancellation? cancellation, ");
        }
        if !named.is_empty() {
            let _ = write!(signature, "{{{named}}}");
        }
        let runner = match home {
            Home::Domain(_) | Home::Share => "",
            Home::App => "_noAccount.",
        };
        let mut arguments = format!("'{}'", command.name);
        let payload = payload.map(|payload| payload.trim_end_matches('?'));
        let has_args = !entries.is_empty();
        if has_args || payload.is_some() || cancellable {
            if has_args {
                let _ = write!(arguments, ", {{{entries}}}");
            } else {
                arguments.push_str(", const {}");
            }
        }
        if payload.is_some() || cancellable {
            let _ = write!(arguments, ", {}", payload.unwrap_or("null"));
        }
        if cancellable {
            arguments.push_str(", cancellation");
        }
        let mut out = String::new();
        doc_lines(&mut out, &command.docs, "  ");
        uses.extend(command.answer.named().map(str::to_owned));
        let check = match command.hints.value("assert") {
            Some(check) => format!("    assert({check});\n"),
            None => String::new(),
        };
        match &self.answer_type(command) {
            Ty::Unit if check.is_empty() => {
                let _ = writeln!(
                    out,
                    "  Future<void> {name}({signature}) => {runner}_call({arguments});"
                );
            }
            Ty::Unit => {
                let _ = writeln!(out, "  Future<void> {name}({signature}) {{");
                out.push_str(&check);
                let _ = writeln!(out, "    return {runner}_call({arguments});");
                let _ = writeln!(out, "  }}");
            }
            Ty::Bytes => {
                let _ = writeln!(
                    out,
                    "  Future<Uint8List?> {name}({signature}) => {runner}_bytes({arguments});"
                );
            }
            answer => {
                let ty = self.dart_type(answer, Reading::Plain)?;
                let needs_local =
                    answer.is_optional() && !self.answer(command, "value")?.ends_with('?');
                let _ = writeln!(out, "  Future<{ty}> {name}({signature}) async {{");
                out.push_str(&check);
                let _ = writeln!(out, "    final result = await {runner}_run({arguments});");
                if needs_local {
                    let _ = writeln!(out, "    final value = result.value;");
                    let _ = writeln!(out, "    return {};", self.answer(command, "value")?);
                } else {
                    let _ = writeln!(out, "    return {};", self.answer(command, "result.value")?);
                }
                let _ = writeln!(out, "  }}");
            }
        }
        Ok(out)
    }

    /// The part of `hub.dart` for each home of commands, by its file name,
    /// and the Rust types they name.
    pub fn command_parts(&self) -> Read<(BTreeMap<String, String>, Vec<String>)> {
        let mut by_home: BTreeMap<Home, Vec<&Command>> = BTreeMap::new();
        for command in &self.commands {
            if !command.is("headless") {
                by_home.entry(Home::of(command)).or_default().push(command);
            }
        }
        let mut parts = BTreeMap::new();
        let mut uses = Vec::new();
        for (home, commands) in by_home {
            let mut body = String::new();
            let _ = writeln!(body, "/// {}", home.docs());
            let _ = writeln!(body, "base mixin {} on CommandRunner {{", home.mixin());
            let mut first = true;
            for command in commands {
                if command.hints.has("manual") {
                    continue;
                }
                if !first {
                    body.push('\n');
                }
                first = false;
                body.push_str(&self.method(command, &home, &mut uses)?);
            }
            body.push_str("}\n");
            parts.insert(home.file(), body);
        }
        Ok((parts, uses))
    }
}
