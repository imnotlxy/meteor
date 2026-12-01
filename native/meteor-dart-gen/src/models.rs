//! Writes the Dart models: a class for each struct, an enum for each enum of
//! names and a sealed class for each tagged enum, with the `fromJson` and
//! `toJson` the direction they travel in needs.

use crate::rust::{Field, Read, Shape, Ty, TypeDef, Unreadable, Variant, camel_from_pascal};
use crate::surface::Surface;
use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;

pub const MODELS_DIR: &str = "lib/models/generated";

/// Words a Dart member cannot be named.
const RESERVED: &[&str] = &[
    "assert", "break", "case", "catch", "class", "const", "continue", "default", "do", "else",
    "enum", "extends", "false", "final", "finally", "for", "if", "in", "is", "new", "null",
    "rethrow", "return", "super", "switch", "this", "throw", "true", "try", "var", "void", "while",
    "with",
];

fn unreadable<T>(what: impl Into<String>) -> Read<T> {
    Err(Unreadable(what.into()))
}

pub fn camel(rust: &str) -> String {
    let mut camel = String::new();
    let mut upper_next = false;
    for letter in rust.chars() {
        if letter == '_' {
            upper_next = true;
        } else if upper_next {
            camel.extend(letter.to_uppercase());
            upper_next = false;
        } else {
            camel.push(letter);
        }
    }
    camel
}

fn pascal(name: &str) -> String {
    let mut letters = name.chars();
    match letters.next() {
        Some(first) => first.to_uppercase().chain(letters).collect(),
        None => String::new(),
    }
}

pub fn doc_lines(out: &mut String, docs: &[String], indent: &str) {
    for line in docs {
        // A link of rustdoc reads in Dart as the code it names.
        let line = line.replace("[`", "`").replace("`]", "`");
        if line.is_empty() {
            let _ = writeln!(out, "{indent}///");
        } else {
            let _ = writeln!(out, "{indent}/// {line}");
        }
    }
}

/// How a field reads in Dart, beyond what its type says.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Reading {
    Plain,
    /// Milliseconds since the epoch as a `DateTime`.
    DateTime,
    /// Milliseconds as a `Duration`.
    Duration,
}

pub fn reading_of(field: &Field, owner: &str) -> Read<Reading> {
    match field.hints.value("reads_as") {
        None => Ok(Reading::Plain),
        Some("DateTime") => Ok(Reading::DateTime),
        Some("Duration") => Ok(Reading::Duration),
        Some(other) => unreadable(format!("{owner}.{}: reads_as = \"{other}\"", field.rust)),
    }
}

pub fn field_name(field: &Field, owner: &str) -> Read<String> {
    let name = match field.hints.value("name") {
        Some(name) => name.to_owned(),
        None => camel(&field.rust),
    };
    if RESERVED.contains(&name.as_str()) {
        return unreadable(format!(
            "{owner}.{} would be the Dart word `{name}`: give it a #[dart(name = ..)]",
            field.rust
        ));
    }
    Ok(name)
}

impl Surface {
    /// The type in Dart.
    pub fn dart_type(&self, ty: &Ty, reading: Reading) -> Read<String> {
        Ok(match ty {
            Ty::Unit => "void".to_owned(),
            Ty::Bool => "bool".to_owned(),
            Ty::Int => match reading {
                Reading::Plain => "int".to_owned(),
                Reading::DateTime => "DateTime".to_owned(),
                Reading::Duration => "Duration".to_owned(),
            },
            Ty::Double => "double".to_owned(),
            Ty::Text => "String".to_owned(),
            Ty::Json => "Object?".to_owned(),
            Ty::Bytes => "Uint8List?".to_owned(),
            Ty::Option(inner) => {
                let inner = self.dart_type(inner, reading)?;
                if inner.ends_with('?') {
                    inner
                } else {
                    format!("{inner}?")
                }
            }
            Ty::List(inner) => format!("List<{}>", self.dart_type(inner, reading)?),
            Ty::Named(name) => match &self.type_of(name)?.shape {
                Shape::Wrapper(inner) => self.dart_type(inner, reading)?,
                _ => self.dart_name(name)?,
            },
        })
    }

    fn unwrapped<'a>(&'a self, ty: &'a Ty) -> Read<&'a Ty> {
        if let Ty::Named(name) = ty
            && let Shape::Wrapper(inner) = &self.type_of(name)?.shape
        {
            return self.unwrapped(inner);
        }
        Ok(ty)
    }

    /// The Dart that reads `source`, an `Object?` that is not null, as the
    /// type.
    pub fn decode(&self, ty: &Ty, reading: Reading, source: &str) -> Read<String> {
        let ty = self.unwrapped(ty)?;
        Ok(match ty {
            Ty::Unit | Ty::Bytes => return unreadable("a field without a value"),
            Ty::Bool => format!("{source} as bool"),
            Ty::Int => match reading {
                Reading::Plain => format!("{source} as int"),
                Reading::DateTime => {
                    format!("DateTime.fromMillisecondsSinceEpoch({source} as int)")
                }
                Reading::Duration => format!("Duration(milliseconds: {source} as int)"),
            },
            Ty::Double => format!("({source} as num).toDouble()"),
            Ty::Text => format!("{source} as String"),
            Ty::Json => source.to_owned(),
            Ty::Option(inner) => self.decode(inner, reading, source)?,
            Ty::List(inner) => {
                let inner = self.unwrapped(inner)?;
                match (inner, reading) {
                    (Ty::Bool, _) => format!("({source} as List<Object?>).cast<bool>()"),
                    (Ty::Int, Reading::Plain) => {
                        format!("({source} as List<Object?>).cast<int>()")
                    }
                    (Ty::Text, _) => format!("({source} as List<Object?>).cast<String>()"),
                    _ => {
                        let item = self.decode(inner, reading, "item")?;
                        format!("({source} as List<Object?>).map((item) => {item}).toList()")
                    }
                }
            }
            Ty::Named(name) => {
                let dart = self.dart_name(name)?;
                let def = self.type_of(name)?;
                match &def.shape {
                    Shape::Names(_) if self.is_external(def) => {
                        format!("enumFromJson({dart}.values, {source} as String)")
                    }
                    Shape::Names(_) if def.hints.value("unknown").is_some() => {
                        format!("{dart}.fromJson({source} as String?)")
                    }
                    Shape::Names(_) => format!("{dart}.fromJson({source} as String)"),
                    Shape::Tuple(_) => format!("{dart}.fromJson({source} as List<Object?>)"),
                    _ => format!("{dart}.fromJson({source} as JsonMap)"),
                }
            }
        })
    }

    /// Whether a `T?` of the type reads with a cast alone.
    fn casts_when_optional(&self, ty: &Ty, reading: Reading) -> Read<bool> {
        Ok(matches!(
            (self.unwrapped(ty)?, reading),
            (Ty::Bool | Ty::Text | Ty::Json, _) | (Ty::Int, Reading::Plain)
        ))
    }

    /// The Dart that turns `value` into what goes on the wire.
    pub fn encode(&self, ty: &Ty, reading: Reading, value: &str) -> Read<String> {
        let ty = self.unwrapped(ty)?;
        Ok(match ty {
            Ty::Unit | Ty::Bytes => return unreadable("a field without a value"),
            Ty::Bool | Ty::Double | Ty::Text | Ty::Json => value.to_owned(),
            Ty::Int => match reading {
                Reading::Plain => value.to_owned(),
                Reading::DateTime => format!("{value}.millisecondsSinceEpoch"),
                Reading::Duration => format!("{value}.inMilliseconds"),
            },
            Ty::Option(inner) => {
                let plain = self.encode(inner, reading, value)?;
                if plain == value {
                    plain
                } else if let Some(member) = plain.strip_prefix(&format!("{value}.")) {
                    format!("{value}?.{member}")
                } else {
                    format!("{value} == null ? null : {plain}")
                }
            }
            Ty::List(inner) => {
                let item = self.encode(inner, reading, "item")?;
                if item == "item" {
                    value.to_owned()
                } else {
                    format!("[for (final item in {value}) {item}]")
                }
            }
            Ty::Named(name) => {
                let def = self.type_of(name)?;
                match &def.shape {
                    Shape::Names(_) if self.is_external(def) => format!("{value}.name"),
                    _ => format!("{value}.toJson()"),
                }
            }
        })
    }

    /// The default Dart falls back on for a field Rust may leave out.
    fn type_default(&self, ty: &Ty) -> Read<Option<&'static str>> {
        Ok(match self.unwrapped(ty)? {
            Ty::Bool => Some("false"),
            Ty::List(_) => Some("const []"),
            Ty::Int => Some("0"),
            _ => None,
        })
    }
}

/// A field as Dart holds it.
struct Member<'a> {
    field: &'a Field,
    name: String,
    ty: String,
    reading: Reading,
    /// What the constructor takes when the caller gives nothing; `None`
    /// makes it required, unless it is nullable.
    default: Option<String>,
}

impl Surface {
    fn members<'a>(&self, fields: &'a [Field], owner: &str) -> Read<Vec<Member<'a>>> {
        let mut members = Vec::new();
        // What Dart has no use for stays on the wire unread.
        for field in fields.iter().filter(|field| !field.hints.has("skip")) {
            let reading = reading_of(field, owner)?;
            members.push(Member {
                name: field_name(field, owner)?,
                ty: self.dart_type(&field.ty, reading)?,
                reading,
                default: field.hints.value("default").map(str::to_owned),
                field,
            });
        }
        Ok(members)
    }

    /// The statements before the constructor call and the argument that
    /// reads the member from `json`.
    fn member_from_json(&self, member: &Member<'_>, json: &str) -> Read<(Option<String>, String)> {
        let field = member.field;
        if field.flatten {
            let Ty::Named(flattened) = &field.ty else {
                return unreadable(format!("{} flattens something unnamed", field.rust));
            };
            let dart = self.dart_name(flattened)?;
            return Ok((None, format!("{dart}.fromJson({json})")));
        }
        let source = format!("{json}['{}']", field.wire);
        let lenient =
            field.hints.has("lenient") || field.hints.has("loose") || field.left_out_when_default;
        let fallback = match (&member.default, lenient) {
            (Some(default), true) => Some(default.clone()),
            (None, true) => self.type_default(&field.ty)?.map(str::to_owned),
            (_, false) => None,
        };
        let inner = match &field.ty {
            Ty::Option(inner) => inner.as_ref(),
            other => other,
        };
        let optional = field.ty.is_optional();
        if let Some(read) = self.enum_with_a_fallback(inner, field, &source)? {
            return Ok((None, read));
        }
        if let Some(read) = self.lenient_enum(inner, field, &source)? {
            return Ok((None, with_fallback(read, fallback.as_deref())));
        }
        let is_enum = match self.unwrapped(inner)? {
            Ty::Named(name) => matches!(self.type_of(name)?.shape, Shape::Names(_)),
            _ => false,
        };
        if field.hints.has("lenient") && fallback.is_none() && !is_enum {
            return unreadable(format!(
                "{}: lenient changes nothing without a default to fall back on",
                field.rust
            ));
        }
        if field.hints.has("loose") {
            let read = self.loose(member, inner, fallback.as_deref(), &source)?;
            return Ok((None, read));
        }
        if !optional && fallback.is_none() {
            return Ok((None, self.decode(&field.ty, member.reading, &source)?));
        }
        if self.casts_when_optional(inner, member.reading)? {
            let read = format!("{}?", self.decode(inner, member.reading, &source)?);
            return Ok((None, with_fallback(read, fallback.as_deref())));
        }
        if matches!(self.unwrapped(inner)?, Ty::Double) {
            let read = format!("({source} as num?)?.toDouble()");
            return Ok((None, with_fallback(read, fallback.as_deref())));
        }
        let local = &member.name;
        let read = self.decode(inner, member.reading, local)?;
        let missing = fallback.as_deref().unwrap_or("null");
        Ok((
            Some(format!("final {local} = {source};")),
            format!("{local} == null ? {missing} : {read}"),
        ))
    }

    /// The Dart that reads `source` so that a value of another type than the
    /// field's reads as a missing one does, rather than failing.
    fn loose(
        &self,
        member: &Member<'_>,
        inner: &Ty,
        fallback: Option<&str>,
        source: &str,
    ) -> Read<String> {
        let field = member.field;
        let optional = field.ty.is_optional();
        Ok(match (self.unwrapped(inner)?, optional, fallback) {
            (Ty::Bool, false, Some("false")) => format!("{source} == true"),
            (Ty::Bool, false, Some("true")) => format!("{source} != false"),
            (Ty::List(_), true, None) => {
                let local = &member.name;
                let read = self.decode(inner, member.reading, local)?;
                let read = read.replacen(&format!("({local} as List<Object?>)"), local, 1);
                format!("switch ({source}) {{ final List<Object?> {local} => {read}, _ => null, }}")
            }
            _ => {
                return unreadable(format!(
                    "{}: loose is for a bool with a default and for an optional list",
                    field.rust
                ));
            }
        })
    }

    /// The Dart that reads the name of an enum from `source` as the variant
    /// the field names for one this build does not know. Unlike `lenient`,
    /// a missing name or something that is none still fails.
    fn enum_with_a_fallback(&self, ty: &Ty, field: &Field, source: &str) -> Read<Option<String>> {
        let Some(unknown) = field.hints.value("unknown") else {
            return Ok(None);
        };
        let at = |what: &str| Unreadable(format!("{}: unknown = \"{unknown}\" {what}", field.rust));
        let Ty::Named(name) = self.unwrapped(ty)? else {
            return Err(at("is on what is no enum"));
        };
        let def = self.type_of(name)?;
        let Shape::Names(variants) = &def.shape else {
            return Err(at("is on what is no enum of names"));
        };
        if field.ty.is_optional() || field.hints.has("lenient") || self.is_external(def) {
            return Err(at("is for a required name of a generated enum"));
        }
        let Some(fallback) = variants
            .iter()
            .find(|variant| variant.rust == unknown && !variant.hints.has("skip"))
        else {
            return Err(at("names no variant"));
        };
        let dart = self.dart_name(name)?;
        let fallback = self.variant_name(fallback, &def.rust)?;
        Ok(Some(format!(
            "{dart}.fromJsonOrNull({source} as String) ?? {dart}.{fallback}"
        )))
    }

    /// The Dart that reads the name of an enum the field may not know from
    /// `source`, when the field asks for that.
    fn lenient_enum(&self, ty: &Ty, field: &Field, source: &str) -> Read<Option<String>> {
        let Ty::Named(name) = self.unwrapped(ty)? else {
            return Ok(None);
        };
        let def = self.type_of(name)?;
        if !matches!(def.shape, Shape::Names(_)) || !field.hints.has("lenient") {
            return Ok(None);
        }
        let dart = self.dart_name(name)?;
        let reads_any_name = def.hints.value("unknown").is_some() && !self.is_external(def);
        if reads_any_name && field.ty.is_optional() {
            // None stays none; only a name it does not know falls back.
            return Ok(None);
        }
        Ok(Some(if self.is_external(def) {
            format!("enumFromJsonOrNull({dart}.values, {source} as String?)")
        } else if reads_any_name {
            format!("{dart}.fromJson({source} as String?)")
        } else {
            format!("{dart}.fromJsonOrNull({source} as String?)")
        }))
    }
}

/// The Dart that makes a list nobody can change of what `read` reads, which
/// `List.unmodifiable` copies: it takes what is mapped as it comes, with no
/// list in between.
pub fn unmodifiable(read: &str) -> String {
    let mapped = read.strip_suffix(".toList()").unwrap_or(read);
    format!("List.unmodifiable({mapped})")
}

fn with_fallback(read: String, fallback: Option<&str>) -> String {
    match fallback {
        Some(fallback) => format!("{read} ?? {fallback}"),
        None => read,
    }
}

/// One generated library of models, as it is put together.
#[derive(Default)]
pub struct Library {
    pub body: String,
    /// The Rust types whose Dart the body names.
    pub uses: BTreeSet<String>,
    pub needs_foundation: bool,
    /// The files, below `lib/`, of the mixins the body names.
    pub mixin_files: BTreeSet<String>,
}

impl Surface {
    fn note_uses(&self, fields: &[Field], library: &mut Library) {
        for field in fields {
            if let Some(name) = field.ty.named() {
                library.uses.insert(name.to_owned());
            }
        }
    }

    /// `with Mixin` of a type, noting where the mixin is.
    fn mixin_clause(&self, def: &TypeDef, library: &mut Library) -> Read<String> {
        let Some(with) = def.hints.value("with") else {
            return Ok(String::new());
        };
        let Some((mixin, file)) = with.split_once('@') else {
            return unreadable(format!(
                "{}: with = \"Mixin@models/file.dart\" names the mixin and its file",
                def.rust
            ));
        };
        library.mixin_files.insert(file.to_owned());
        Ok(format!(" with {mixin}"))
    }

    fn constructor(&self, out: &mut String, class: &str, members: &[Member<'_>]) {
        if members.is_empty() {
            let _ = writeln!(out, "  const {class}();");
            return;
        }
        let positional: Vec<_> = members
            .iter()
            .filter(|member| member.field.hints.has("positional"))
            .collect();
        let named: Vec<_> = members
            .iter()
            .filter(|member| !member.field.hints.has("positional"))
            .collect();
        let _ = write!(out, "  const {class}(");
        for member in &positional {
            let _ = write!(out, "this.{}, ", member.name);
        }
        if !named.is_empty() {
            out.push('{');
            for member in &named {
                match (&member.default, member.ty.ends_with('?')) {
                    (Some(default), _) => {
                        let _ = write!(out, "this.{} = {default}, ", member.name);
                    }
                    (None, true) => {
                        let _ = write!(out, "this.{}, ", member.name);
                    }
                    (None, false) => {
                        let _ = write!(out, "required this.{}, ", member.name);
                    }
                }
            }
            out.push('}');
        }
        out.push_str(");\n");
    }

    fn constructor_call(
        &self,
        class: &str,
        members: &[Member<'_>],
        json: &str,
    ) -> Read<(Vec<String>, String)> {
        let mut locals = Vec::new();
        let mut call = String::new();
        let constant = if members.is_empty() { "const " } else { "" };
        let _ = write!(call, "{constant}{class}(");
        for member in members {
            let (local, argument) = self.member_from_json(member, json)?;
            locals.extend(local);
            if member.field.hints.has("positional") {
                let _ = write!(call, "{argument}, ");
            } else {
                let _ = write!(call, "{}: {argument}, ", member.name);
            }
        }
        call.push(')');
        Ok((locals, call))
    }

    fn reader(&self, out: &mut String, class: &str, members: &[Member<'_>]) -> Read<()> {
        let (locals, call) = self.constructor_call(class, members, "json")?;
        let ignored = if members.is_empty() {
            "// ignore: avoid_unused_constructor_parameters\n  "
        } else {
            ""
        };
        if locals.is_empty() {
            let _ = writeln!(
                out,
                "  {ignored}factory {class}.fromJson(JsonMap json) => {call};"
            );
        } else {
            let _ = writeln!(out, "  factory {class}.fromJson(JsonMap json) {{");
            for local in locals {
                let _ = writeln!(out, "    {local}");
            }
            let _ = writeln!(out, "    return {call};");
            let _ = writeln!(out, "  }}");
        }
        Ok(())
    }

    /// The entries of the map a `toJson` builds from the members.
    pub fn json_entries(&self, members: &[(&Field, String, Reading)]) -> Read<String> {
        let mut entries = String::new();
        for (field, value, reading) in members {
            let encoded = self.encode(&field.ty, *reading, value)?;
            if field.flatten {
                let _ = write!(entries, "...{encoded}, ");
            } else if field.hints.has("skip_if_null") {
                let _ = write!(entries, "'{}': ?{encoded}, ", field.wire);
            } else {
                let _ = write!(entries, "'{}': {encoded}, ", field.wire);
            }
        }
        Ok(entries)
    }

    fn writer(
        &self,
        out: &mut String,
        members: &[Member<'_>],
        tag: Option<(&str, &str)>,
        overrides: bool,
    ) -> Read<()> {
        let fields: Vec<_> = members
            .iter()
            .map(|member| (member.field, member.name.clone(), member.reading))
            .collect();
        let mut entries = String::new();
        if let Some((tag, wire)) = tag {
            let _ = write!(entries, "'{tag}': '{wire}', ");
        }
        entries.push_str(&self.json_entries(&fields)?);
        if overrides {
            out.push_str("\n  @override");
        }
        let _ = writeln!(out, "\n  JsonMap toJson() => {{{entries}}};");
        Ok(())
    }

    fn copy_with(&self, out: &mut String, class: &str, members: &[Member<'_>]) {
        let _ = write!(out, "\n  {class} copyWith({{");
        for member in members {
            let ty = member.ty.trim_end_matches('?');
            let _ = write!(out, "{ty}? {}, ", member.name);
        }
        let _ = write!(out, "}}) => {class}(");
        for member in members {
            let name = &member.name;
            let _ = write!(out, "{name}: {name} ?? this.{name}, ");
        }
        out.push_str(");\n");
    }

    fn equality(
        &self,
        out: &mut String,
        class: &str,
        members: &[Member<'_>],
        library: &mut Library,
    ) {
        let _ = write!(
            out,
            "\n  @override\n  bool operator ==(Object other) =>\n      other is {class}"
        );
        let mut hashes = Vec::new();
        for member in members {
            let name = &member.name;
            if member.ty.starts_with("List<") {
                library.needs_foundation = true;
                let _ = write!(out, " && listEquals(other.{name}, {name})");
                if member.ty.ends_with('?') {
                    hashes.push(format!("{name} == null ? null : Object.hashAll({name}!)"));
                } else {
                    hashes.push(format!("Object.hashAll({name})"));
                }
            } else {
                let _ = write!(out, " && other.{name} == {name}");
                hashes.push(name.clone());
            }
        }
        out.push_str(";\n\n  @override\n  int get hashCode => ");
        match hashes.as_slice() {
            [] => out.push('0'),
            [one] if !one.starts_with("Object.") && !one.contains(' ') => {
                let _ = write!(out, "{one}.hashCode");
            }
            few if few.len() <= 20 && few.len() >= 2 => {
                let _ = write!(out, "Object.hash({})", few.join(", "));
            }
            many => {
                let _ = write!(out, "Object.hashAll([{}])", many.join(", "));
            }
        }
        out.push_str(";\n");
    }

    fn class(&self, def: &TypeDef, fields: &[Field], library: &mut Library) -> Read<()> {
        let class = self.dart_name(&def.rust)?;
        let members = self.members(fields, &def.rust)?;
        self.note_uses(fields, library);
        let mixin = self.mixin_clause(def, library)?;
        let mut out = String::new();
        doc_lines(&mut out, &def.docs, "");
        let _ = writeln!(out, "class {class}{mixin} {{");
        for member in &members {
            doc_lines(&mut out, &member.field.docs, "  ");
            let _ = writeln!(out, "  final {} {};", member.ty, member.name);
        }
        if !members.is_empty() {
            out.push('\n');
        }
        self.constructor(&mut out, &class, &members);
        for (name, value) in def.hints.list("constants") {
            let Some(value) = value else {
                return unreadable(format!("{}: constants({name}) has no value", def.rust));
            };
            let _ = writeln!(out, "\n  static const {name} = {value};");
        }
        if def.serializes {
            out.push('\n');
            self.reader(&mut out, &class, &members)?;
        }
        if def.deserializes || def.hints.has("to_json") {
            if fields.iter().any(|field| field.hints.has("skip")) {
                return unreadable(format!(
                    "{}: Rust reads it, so Dart cannot skip a field of it",
                    def.rust
                ));
            }
            self.writer(&mut out, &members, None, false)?;
        }
        if def.hints.has("copy_with") {
            self.copy_with(&mut out, &class, &members);
        }
        if def.hints.has("equality") {
            self.equality(&mut out, &class, &members, library);
        }
        out.push_str("}\n\n");
        library.body.push_str(&out);
        Ok(())
    }

    pub fn variant_name(&self, variant: &Variant, owner: &str) -> Read<String> {
        let name = match variant.hints.value("name") {
            Some(name) => name.to_owned(),
            None => camel_from_pascal(&variant.rust),
        };
        if RESERVED.contains(&name.as_str()) {
            return unreadable(format!(
                "{owner}::{} would be the Dart word `{name}`: give it a #[dart(name = ..)]",
                variant.rust
            ));
        }
        Ok(name)
    }

    fn names(&self, def: &TypeDef, variants: &[Variant], library: &mut Library) -> Read<()> {
        let dart = self.dart_name(&def.rust)?;
        let mixin = self.mixin_clause(def, library)?;
        let mut out = String::new();
        doc_lines(&mut out, &def.docs, "");
        let _ = writeln!(out, "enum {dart}{mixin} {{");
        // What Dart is not to tell apart reads as an unknown name.
        let variants: Vec<&Variant> = variants
            .iter()
            .filter(|variant| !variant.hints.has("skip"))
            .collect();
        let mut named = Vec::new();
        for (at, variant) in variants.iter().enumerate() {
            let name = self.variant_name(variant, &def.rust)?;
            doc_lines(&mut out, &variant.docs, "  ");
            let end = if at + 1 == variants.len() { ";" } else { "," };
            let _ = writeln!(out, "  {name}{end}");
            named.push((name, variant.wire.clone()));
        }
        let mut arms = String::new();
        for (name, wire) in &named {
            let _ = write!(arms, "'{wire}' => {name}, ");
        }
        match def.hints.value("unknown") {
            Some(unknown) => {
                let Some(fallback) = variants.iter().find(|variant| variant.rust == unknown) else {
                    return unreadable(format!("{}: no variant {unknown}", def.rust));
                };
                let fallback = self.variant_name(fallback, &def.rust)?;
                let _ = writeln!(
                    out,
                    "\n  /// A name this build does not know, or none, reads as [{fallback}]."
                );
                let _ = writeln!(
                    out,
                    "  static {dart} fromJson(String? name) => switch (name) {{{arms}_ => {fallback}, }};"
                );
            }
            None => {
                let _ = writeln!(
                    out,
                    "\n  /// Rust knows every name it sends, so another one means the two\n  /// halves of one build disagree, which fails loudly."
                );
                let _ = writeln!(
                    out,
                    "  static {dart} fromJson(String name) => switch (name) {{{arms}_ => throw StateError('Unknown {dart}: $name'), }};"
                );
            }
        }
        let _ = writeln!(
            out,
            "\n  /// `null` for a name this build does not know, and for none."
        );
        let _ = writeln!(
            out,
            "  static {dart}? fromJsonOrNull(String? name) => switch (name) {{{arms}_ => null, }};"
        );
        if named.iter().all(|(name, wire)| name == wire) {
            let _ = writeln!(out, "\n  String toJson() => name;");
        } else {
            let mut arms = String::new();
            for (name, wire) in &named {
                let _ = write!(arms, "{name} => '{wire}', ");
            }
            let _ = writeln!(out, "\n  String toJson() => switch (this) {{{arms}}};");
        }
        out.push_str("}\n\n");
        library.body.push_str(&out);
        Ok(())
    }

    fn union(
        &self,
        def: &TypeDef,
        tag: &str,
        variants: &[Variant],
        library: &mut Library,
    ) -> Read<()> {
        let dart = self.dart_name(&def.rust)?;
        let mixin = self.mixin_clause(def, library)?;
        let prefix = def.hints.value("prefix").unwrap_or(&dart).to_owned();
        let sends = def.deserializes || def.hints.has("to_json");
        let mut classes = Vec::new();
        for variant in variants {
            let class = match variant.hints.value("name") {
                Some(name) => name.to_owned(),
                None => format!("{prefix}{}", pascal(&variant.rust)),
            };
            classes.push(class);
        }
        let mut out = String::new();
        doc_lines(&mut out, &def.docs, "");
        let _ = writeln!(out, "sealed class {dart}{mixin} {{");
        let _ = writeln!(out, "  const {dart}();");
        if def.serializes {
            let mut arms = String::new();
            for (variant, class) in variants.iter().zip(&classes) {
                if variant.fields.is_empty() {
                    let _ = write!(arms, "'{}' => const {class}(), ", variant.wire);
                } else {
                    let _ = write!(arms, "'{}' => {class}.fromJson(json), ", variant.wire);
                }
            }
            let unknown = match def.hints.value("unknown") {
                Some(unknown) => {
                    let known = variants.iter().zip(&classes);
                    let Some((_, class)) = known
                        .filter(|(variant, _)| variant.fields.is_empty())
                        .find(|(variant, _)| variant.rust == unknown)
                    else {
                        return unreadable(format!(
                            "{}: no variant {unknown} without fields",
                            def.rust
                        ));
                    };
                    format!("_ => const {class}(), ")
                }
                None => format!("final {tag} => throw FormatException('Unknown {dart}: ${tag}'), "),
            };
            let _ = writeln!(
                out,
                "\n  factory {dart}.fromJson(JsonMap json) => switch (json['{tag}'] as String) {{{arms}{unknown}}};"
            );
        }
        if sends {
            let _ = writeln!(out, "\n  JsonMap toJson();");
        }
        out.push_str("}\n\n");
        for (variant, class) in variants.iter().zip(&classes) {
            let owner = format!("{}::{}", def.rust, variant.rust);
            let members = self.members(&variant.fields, &owner)?;
            self.note_uses(&variant.fields, library);
            doc_lines(&mut out, &variant.docs, "");
            let _ = writeln!(out, "final class {class} extends {dart} {{");
            for member in &members {
                doc_lines(&mut out, &member.field.docs, "  ");
                let _ = writeln!(out, "  final {} {};", member.ty, member.name);
            }
            if !members.is_empty() {
                out.push('\n');
            }
            self.constructor(&mut out, class, &members);
            if def.serializes && !members.is_empty() {
                out.push('\n');
                self.reader(&mut out, class, &members)?;
            }
            if sends {
                self.writer(&mut out, &members, Some((tag, &variant.wire)), true)?;
            }
            out.push_str("}\n\n");
        }
        library.body.push_str(&out);
        Ok(())
    }

    /// A class read from and written as a list of its fields, in their order.
    fn tuple(&self, def: &TypeDef, fields: &[Field], library: &mut Library) -> Read<()> {
        let class = self.dart_name(&def.rust)?;
        let members = self.members(fields, &def.rust)?;
        self.note_uses(fields, library);
        let mixin = self.mixin_clause(def, library)?;
        let mut out = String::new();
        doc_lines(&mut out, &def.docs, "");
        let _ = writeln!(out, "class {class}{mixin} {{");
        for member in &members {
            doc_lines(&mut out, &member.field.docs, "  ");
            let _ = writeln!(out, "  final {} {};", member.ty, member.name);
        }
        out.push('\n');
        self.constructor(&mut out, &class, &members);
        if def.serializes {
            let mut arguments = String::new();
            for (at, member) in members.iter().enumerate() {
                let read = self.decode(&member.field.ty, member.reading, &format!("json[{at}]"))?;
                let _ = write!(arguments, "{}: {read}, ", member.name);
            }
            let _ = writeln!(
                out,
                "\n  factory {class}.fromJson(List<Object?> json) => {class}({arguments});"
            );
        }
        if def.deserializes || def.hints.has("to_json") {
            let mut items = String::new();
            for member in &members {
                let written = self.encode(&member.field.ty, member.reading, &member.name)?;
                let _ = write!(items, "{written}, ");
            }
            let _ = writeln!(out, "\n  List<Object?> toJson() => [{items}];");
        }
        out.push_str("}\n\n");
        library.body.push_str(&out);
        Ok(())
    }

    /// A sealed class with a class for each variant, which holds the value
    /// under the key that names the variant.
    fn keyed(&self, def: &TypeDef, variants: &[Variant], library: &mut Library) -> Read<()> {
        let dart = self.dart_name(&def.rust)?;
        let mixin = self.mixin_clause(def, library)?;
        let prefix = def.hints.value("prefix").unwrap_or(&dart).to_owned();
        let sends = def.deserializes || def.hints.has("to_json");
        let mut out = String::new();
        doc_lines(&mut out, &def.docs, "");
        let _ = writeln!(out, "sealed class {dart}{mixin} {{");
        let _ = writeln!(out, "  const {dart}();");
        let mut classes = Vec::new();
        for variant in variants {
            let class = match variant.hints.value("name") {
                Some(name) => name.to_owned(),
                None => format!("{prefix}{}", pascal(&variant.rust)),
            };
            let [field] = variant.fields.as_slice() else {
                return unreadable(format!("{}::{} wraps no one value", def.rust, variant.rust));
            };
            classes.push((variant, field, class));
        }
        if def.serializes {
            let mut arms = String::new();
            for (variant, field, class) in &classes {
                let read = self.decode(&field.ty, Reading::Plain, "value")?;
                let _ = write!(
                    arms,
                    "{{'{}': final Object value}} => {class}({read}), ",
                    variant.wire
                );
            }
            let _ = writeln!(
                out,
                "\n  factory {dart}.fromJson(JsonMap json) => switch (json) {{{arms}_ => throw FormatException('Unknown {dart}: ${{json.keys}}'), }};"
            );
        }
        if sends {
            let _ = writeln!(out, "\n  JsonMap toJson();");
        }
        out.push_str("}\n\n");
        for (variant, field, class) in &classes {
            self.note_uses(std::slice::from_ref(*field), library);
            let ty = self.dart_type(&field.ty, Reading::Plain)?;
            doc_lines(&mut out, &variant.docs, "");
            let _ = writeln!(out, "final class {class} extends {dart} {{");
            let _ = writeln!(out, "  final {ty} value;\n");
            let _ = writeln!(out, "  const {class}(this.value);");
            if sends {
                let written = self.encode(&field.ty, Reading::Plain, "value")?;
                let _ = writeln!(
                    out,
                    "\n  @override\n  JsonMap toJson() => {{'{}': {written}}};",
                    variant.wire
                );
            }
            out.push_str("}\n\n");
        }
        library.body.push_str(&out);
        Ok(())
    }

    /// The generated libraries of models, by the module of `meteor-dto` they
    /// come from.
    pub fn model_libraries(&self) -> Read<BTreeMap<String, Library>> {
        let mut libraries: BTreeMap<String, Library> = BTreeMap::new();
        for name in &self.generated {
            let def = self.type_of(name)?;
            let library = libraries.entry(def.module.clone()).or_default();
            match &def.shape {
                Shape::Struct(fields) => self.class(def, fields, library)?,
                Shape::Names(variants) => self.names(def, variants, library)?,
                Shape::Union { tag, variants } => self.union(def, tag, variants, library)?,
                Shape::Tuple(fields) => self.tuple(def, fields, library)?,
                Shape::Keyed(variants) => self.keyed(def, variants, library)?,
                Shape::Wrapper(_) => {}
            }
        }
        libraries.retain(|_, library| !library.body.is_empty());
        Ok(libraries)
    }
}
