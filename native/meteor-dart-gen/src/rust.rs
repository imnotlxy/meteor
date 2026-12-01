//! Reads what Rust says of the surface: the types of `meteor-dto` with their
//! serde and `#[dart(...)]` attributes, the command table and the event
//! lists. Reading the source rather than the compiled types keeps the doc
//! comments, and costs the app's build nothing.

use proc_macro2::{TokenStream, TokenTree};
use std::collections::BTreeMap;
use std::fmt;
use std::fs;
use std::path::Path;
use syn::punctuated::Punctuated;
use syn::{
    Attribute, Expr, ExprLit, Fields, GenericArgument, Item, Lit, Meta, PathArguments, Token, Type,
};

/// Why the surface could not be read, with where.
#[derive(Debug)]
pub struct Unreadable(pub String);

impl fmt::Display for Unreadable {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.0)
    }
}

impl std::error::Error for Unreadable {}

pub type Read<T> = Result<T, Unreadable>;

fn unreadable<T>(what: impl Into<String>) -> Read<T> {
    Err(Unreadable(what.into()))
}

/// A type as a field, an argument or an answer names it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Ty {
    Unit,
    Bool,
    Int,
    Double,
    Text,
    /// `serde_json::Value`: whatever JSON holds.
    Json,
    /// The raw bytes a command answers with.
    Bytes,
    Option(Box<Ty>),
    List(Box<Ty>),
    Named(String),
}

impl Ty {
    pub fn named(&self) -> Option<&str> {
        match self {
            Ty::Named(name) => Some(name),
            Ty::Option(inner) | Ty::List(inner) => inner.named(),
            _ => None,
        }
    }

    pub fn is_optional(&self) -> bool {
        matches!(self, Ty::Option(_))
    }
}

/// The `#[dart(...)]` of a type, a field, a variant, a command or an event:
/// its flags and its `key = "value"` pairs, and `key(a, b)` lists.
#[derive(Clone, Debug, Default)]
pub struct Hints {
    flags: Vec<String>,
    values: BTreeMap<String, String>,
    lists: BTreeMap<String, Vec<(String, Option<String>)>>,
}

impl Hints {
    pub fn has(&self, flag: &str) -> bool {
        self.flags.iter().any(|known| known == flag)
    }

    pub fn value(&self, key: &str) -> Option<&str> {
        self.values.get(key).map(String::as_str)
    }

    /// The entries of `key(a, b = "c")`, each with its value if it has one.
    pub fn list(&self, key: &str) -> &[(String, Option<String>)] {
        self.lists.get(key).map_or(&[], Vec::as_slice)
    }

    fn read(&mut self, attr: &Attribute, known: &Known) -> Read<()> {
        let metas = attr
            .parse_args_with(Punctuated::<Meta, Token![,]>::parse_terminated)
            .map_err(|error| Unreadable(format!("#[dart] that does not parse: {error}")))?;
        for meta in metas {
            let name = path_name(meta.path());
            match meta {
                Meta::Path(_) if known.flags.contains(&name.as_str()) => {
                    if self.has(&name) {
                        return unreadable(format!("#[dart({name})] is said twice"));
                    }
                    self.flags.push(name);
                }
                Meta::NameValue(pair) if known.values.contains(&name.as_str()) => {
                    let value = literal(&pair.value)?;
                    if self.values.insert(name.clone(), value).is_some() {
                        return unreadable(format!("#[dart({name} = ..)] is said twice"));
                    }
                }
                Meta::List(list) if known.list(&name).is_some() => {
                    let entries_have_values = known.list(&name) == Some(Entries::WithValues);
                    let entries = list
                        .parse_args_with(Punctuated::<Meta, Token![,]>::parse_terminated)
                        .map_err(|error| Unreadable(format!("#[dart({name}(..))]: {error}")))?;
                    let mut read = Vec::new();
                    for entry in entries {
                        let entry_name = path_name(entry.path());
                        if read.iter().any(|(known, _)| known == &entry_name) {
                            return unreadable(format!(
                                "#[dart({name}({entry_name}))] is said twice"
                            ));
                        }
                        match entry {
                            Meta::Path(_) if !entries_have_values => read.push((entry_name, None)),
                            Meta::NameValue(pair) if entries_have_values => {
                                read.push((entry_name, Some(literal(&pair.value)?)));
                            }
                            Meta::Path(_) => {
                                return unreadable(format!(
                                    "#[dart({name}({entry_name}))] lacks its value: \
                                     {name}({entry_name} = \"..\")"
                                ));
                            }
                            Meta::NameValue(_) => {
                                return unreadable(format!(
                                    "#[dart({name}({entry_name} = ..))] takes no value"
                                ));
                            }
                            Meta::List(_) => {
                                return unreadable(format!("#[dart({name}({entry_name}(..)))]"));
                            }
                        }
                    }
                    if self.lists.insert(name.clone(), read).is_some() {
                        return unreadable(format!("#[dart({name}(..))] is said twice"));
                    }
                }
                _ => {
                    return unreadable(format!(
                        "#[dart({name})] is not something {} can say",
                        known.of
                    ));
                }
            }
        }
        Ok(())
    }
}

/// What `#[dart(...)]` may say in one place, so that a misspelt hint fails
/// rather than being passed over.
struct Known {
    of: &'static str,
    flags: &'static [&'static str],
    values: &'static [&'static str],
    lists: &'static [(&'static str, Entries)],
}

/// Whether each entry of a `key(..)` list is a name alone or `name = ".."`.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Entries {
    Names,
    WithValues,
}

impl Known {
    fn list(&self, name: &str) -> Option<Entries> {
        let found = self.lists.iter().find(|(known, _)| *known == name);
        found.map(|(_, entries)| *entries)
    }
}

const OF_A_TYPE: Known = Known {
    of: "a type",
    flags: &["copy_with", "equality", "root", "to_json"],
    values: &["name", "external", "with", "unknown", "prefix"],
    lists: &[("constants", Entries::WithValues)],
};

const OF_A_FIELD: Known = Known {
    of: "a field",
    flags: &["lenient", "loose", "skip_if_null", "positional", "skip"],
    values: &["name", "default", "reads_as", "unknown"],
    lists: &[],
};

const OF_A_VARIANT: Known = Known {
    of: "a variant",
    flags: &["skip"],
    values: &["name"],
    lists: &[],
};

const OF_A_COMMAND: Known = Known {
    of: "a command",
    flags: &["manual", "unmodifiable", "nullable_answer"],
    values: &["name", "payload", "assert"],
    lists: &[
        ("positional", Entries::Names),
        ("rename", Entries::WithValues),
        ("default", Entries::WithValues),
        ("omit", Entries::Names),
    ],
};

const OF_AN_EVENT: Known = Known {
    of: "an event",
    flags: &["manual", "unmodifiable"],
    values: &["name"],
    lists: &[],
};

fn path_name(path: &syn::Path) -> String {
    path.segments
        .last()
        .map(|segment| segment.ident.to_string())
        .unwrap_or_default()
}

fn literal(expr: &Expr) -> Read<String> {
    match expr {
        Expr::Lit(ExprLit {
            lit: Lit::Str(text),
            ..
        }) => Ok(text.value()),
        _ => unreadable("a hint whose value is no string literal"),
    }
}

fn docs_of(attrs: &[Attribute]) -> Vec<String> {
    let mut docs = Vec::new();
    for attr in attrs {
        if let Meta::NameValue(pair) = &attr.meta
            && pair.path.is_ident("doc")
            && let Ok(line) = literal(&pair.value)
        {
            docs.push(line.strip_prefix(' ').unwrap_or(&line).to_owned());
        }
    }
    docs
}

fn hints_of(attrs: &[Attribute], known: &Known) -> Read<Hints> {
    let mut hints = Hints::default();
    for attr in attrs.iter().filter(|attr| attr.path().is_ident("dart")) {
        hints.read(attr, known)?;
    }
    Ok(hints)
}

/// What serde was told of a container, a variant or a field.
#[derive(Default)]
struct Serde {
    rename: Option<String>,
    rename_all: Option<String>,
    rename_all_fields: Option<String>,
    tag: Option<String>,
    transparent: bool,
    deny_unknown_fields: bool,
    default: bool,
    flatten: bool,
    skip: bool,
    other: bool,
    skip_serializing_if: Option<String>,
    /// The type serde writes the container as, and reads it from.
    into: Option<String>,
    from: Option<String>,
}

fn serde_of(attrs: &[Attribute]) -> Read<Serde> {
    let mut serde = Serde::default();
    for attr in attrs.iter().filter(|attr| attr.path().is_ident("serde")) {
        let metas = attr
            .parse_args_with(Punctuated::<Meta, Token![,]>::parse_terminated)
            .map_err(|error| Unreadable(format!("#[serde] that does not parse: {error}")))?;
        for meta in metas {
            let name = path_name(meta.path());
            let value = match &meta {
                Meta::NameValue(pair) => Some(literal(&pair.value)?),
                _ => None,
            };
            match (name.as_str(), value) {
                ("rename", Some(value)) => serde.rename = Some(value),
                ("rename_all", Some(value)) => serde.rename_all = Some(value),
                ("rename_all_fields", Some(value)) => serde.rename_all_fields = Some(value),
                ("tag", Some(value)) => serde.tag = Some(value),
                ("skip_serializing_if", Some(value)) => serde.skip_serializing_if = Some(value),
                ("default", _) => serde.default = true,
                ("transparent", None) => serde.transparent = true,
                ("deny_unknown_fields", None) => serde.deny_unknown_fields = true,
                ("flatten", None) => serde.flatten = true,
                ("skip", None) => serde.skip = true,
                ("other", None) => serde.other = true,
                ("into", Some(value)) => serde.into = Some(value),
                ("from", Some(value)) => serde.from = Some(value),
                (other, _) => return unreadable(format!("#[serde({other})] is not handled")),
            }
        }
    }
    Ok(serde)
}

fn derives(attrs: &[Attribute], wanted: &str) -> bool {
    attrs
        .iter()
        .filter(|attr| attr.path().is_ident("derive"))
        .any(|attr| {
            attr.parse_args_with(Punctuated::<syn::Path, Token![,]>::parse_terminated)
                .is_ok_and(|paths| paths.iter().any(|path| path_name(path) == wanted))
        })
}

fn camel_from_snake(name: &str) -> String {
    let mut camel = String::new();
    let mut upper_next = false;
    for letter in name.chars() {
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

pub fn camel_from_pascal(name: &str) -> String {
    let mut letters = name.chars();
    match letters.next() {
        Some(first) => first.to_lowercase().chain(letters).collect(),
        None => String::new(),
    }
}

/// The name of a field on the wire.
fn wire_field(rust: &str, own: &Serde, rename_all: Option<&str>) -> Read<String> {
    if let Some(rename) = &own.rename {
        return Ok(rename.clone());
    }
    match rename_all {
        None => Ok(rust.to_owned()),
        Some("camelCase") => Ok(camel_from_snake(rust)),
        Some(other) => unreadable(format!("rename_all = \"{other}\" is not handled")),
    }
}

fn wire_variant(rust: &str, own: &Serde, rename_all: Option<&str>) -> Read<String> {
    if let Some(rename) = &own.rename {
        return Ok(rename.clone());
    }
    match rename_all {
        None => Ok(rust.to_owned()),
        Some("camelCase") => Ok(camel_from_pascal(rust)),
        Some(other) => unreadable(format!("rename_all = \"{other}\" is not handled")),
    }
}

pub fn ty_of(ty: &Type) -> Read<Ty> {
    match ty {
        Type::Tuple(tuple) if tuple.elems.is_empty() => Ok(Ty::Unit),
        Type::Path(path) => {
            let Some(last) = path.path.segments.last() else {
                return unreadable("a type without a name");
            };
            let name = last.ident.to_string();
            let argument = || -> Read<Ty> {
                let PathArguments::AngleBracketed(arguments) = &last.arguments else {
                    return unreadable(format!("{name} without its argument"));
                };
                match arguments.args.first() {
                    Some(GenericArgument::Type(inner)) => ty_of(inner),
                    _ => unreadable(format!("{name} without its argument")),
                }
            };
            Ok(match name.as_str() {
                "bool" => Ty::Bool,
                "u8" | "u16" | "u32" | "u64" | "usize" | "i32" | "i64" => Ty::Int,
                "f32" | "f64" => Ty::Double,
                "String" | "PathBuf" => Ty::Text,
                "Value" => Ty::Json,
                "Bytes" => Ty::Bytes,
                "Option" => Ty::Option(Box::new(argument()?)),
                "Vec" => Ty::List(Box::new(argument()?)),
                "Box" | "Arc" => argument()?,
                _ => Ty::Named(name),
            })
        }
        _ => unreadable("a type that is neither a name nor ()"),
    }
}

#[derive(Clone, Debug)]
pub struct Field {
    pub rust: String,
    pub wire: String,
    pub ty: Ty,
    pub docs: Vec<String>,
    /// Its fields are those of the object it is in.
    pub flatten: bool,
    /// Rust reads a missing one as the default of its type.
    pub defaults_when_missing: bool,
    /// Rust leaves it out when it is the default of its type.
    pub left_out_when_default: bool,
    pub hints: Hints,
}

#[derive(Clone, Debug)]
pub struct Variant {
    pub rust: String,
    pub wire: String,
    pub docs: Vec<String>,
    pub fields: Vec<Field>,
    /// Stands for every name Rust does not know, when it reads one.
    pub is_other: bool,
    pub hints: Hints,
}

#[derive(Clone, Debug)]
pub enum Shape {
    Struct(Vec<Field>),
    /// An enum of names.
    Names(Vec<Variant>),
    /// An enum whose variants carry fields beside the tag that tells them
    /// apart.
    Union {
        tag: String,
        variants: Vec<Variant>,
    },
    /// Reads as what it wraps.
    Wrapper(Ty),
    /// A struct that serde writes as the tuple of its fields, in their order:
    /// a list with an item for each.
    Tuple(Vec<Field>),
    /// An enum that serde tags externally, each variant wrapping one value:
    /// an object whose only key names the variant and holds the value. The
    /// one field of each variant is named after its key.
    Keyed(Vec<Variant>),
}

#[derive(Clone, Debug)]
pub struct TypeDef {
    pub rust: String,
    /// The file it is in below `meteor-dto/src`, without the extension.
    pub module: String,
    pub docs: Vec<String>,
    pub shape: Shape,
    /// Rust sends it.
    pub serializes: bool,
    /// Rust reads it.
    pub deserializes: bool,
    pub refuses_unknown_fields: bool,
    pub hints: Hints,
    /// Its place among the types, in the order of the files and of each
    /// file.
    pub position: usize,
}

fn fields_of(fields: &Fields, rename_all: Option<&str>, owner: &str) -> Read<Vec<Field>> {
    let Fields::Named(named) = fields else {
        return unreadable(format!("{owner} has fields without names"));
    };
    let mut read = Vec::new();
    for field in &named.named {
        let Some(ident) = &field.ident else {
            continue;
        };
        let rust = ident.to_string();
        let rust = rust.strip_prefix("r#").unwrap_or(&rust).to_owned();
        let at = |error: Unreadable| Unreadable(format!("{owner}.{rust}: {error}"));
        let serde = serde_of(&field.attrs).map_err(at)?;
        if serde.skip {
            continue;
        }
        let ty = ty_of(&field.ty).map_err(at)?;
        read.push(Field {
            wire: wire_field(&rust, &serde, rename_all).map_err(at)?,
            docs: docs_of(&field.attrs),
            flatten: serde.flatten,
            defaults_when_missing: serde.default || ty.is_optional(),
            left_out_when_default: serde.skip_serializing_if.is_some(),
            hints: hints_of(&field.attrs, &OF_A_FIELD).map_err(at)?,
            rust,
            ty,
        });
    }
    Ok(read)
}

fn type_of(item: &Item, module: &str) -> Read<Option<TypeDef>> {
    let (attrs, ident) = match item {
        Item::Struct(item) => (&item.attrs, &item.ident),
        Item::Enum(item) => (&item.attrs, &item.ident),
        _ => return Ok(None),
    };
    let serializes = derives(attrs, "Serialize");
    let deserializes = derives(attrs, "Deserialize");
    if !serializes && !deserializes {
        return Ok(None);
    }
    let rust = ident.to_string();
    let at = |error: Unreadable| Unreadable(format!("{rust}: {error}"));
    let serde = serde_of(attrs).map_err(at)?;
    let shape = match item {
        Item::Struct(item) => match &item.fields {
            Fields::Unnamed(unnamed) if unnamed.unnamed.len() == 1 => {
                let Some(inner) = unnamed.unnamed.first() else {
                    return unreadable(format!("{rust} wraps nothing"));
                };
                Shape::Wrapper(ty_of(&inner.ty).map_err(at)?)
            }
            fields => {
                let rename_all = serde.rename_all.as_deref();
                let mut fields = fields_of(fields, rename_all, &rust)?;
                if serde.default {
                    for field in &mut fields {
                        field.defaults_when_missing = true;
                    }
                }
                match &serde.into {
                    Some(into) => tuple_of(into, serde.from.as_deref(), fields).map_err(at)?,
                    None => Shape::Struct(fields),
                }
            }
        },
        Item::Enum(item) => {
            let mut variants = Vec::new();
            for variant in &item.variants {
                let name = variant.ident.to_string();
                let own = serde_of(&variant.attrs).map_err(at)?;
                let field_names = own
                    .rename_all
                    .as_deref()
                    .or(serde.rename_all_fields.as_deref());
                let owner = format!("{rust}::{name}");
                let wire = wire_variant(&name, &own, serde.rename_all.as_deref()).map_err(at)?;
                let fields = match &variant.fields {
                    Fields::Unit if serde.tag.is_some() && serde.deny_unknown_fields => {
                        return unreadable(format!(
                            "{owner} refuses unknown fields but has none: serde passes over \
                             what is beside the tag of such a variant, so write `{name} {{}}`"
                        ));
                    }
                    Fields::Unit => Vec::new(),
                    Fields::Unnamed(unnamed)
                        if serde.tag.is_none() && unnamed.unnamed.len() == 1 =>
                    {
                        let Some(inner) = unnamed.unnamed.first() else {
                            return unreadable(format!("{owner} wraps nothing"));
                        };
                        let ty = ty_of(&inner.ty).map_err(at)?;
                        vec![Field {
                            rust: "0".to_owned(),
                            wire: wire.clone(),
                            ty,
                            docs: Vec::new(),
                            flatten: false,
                            defaults_when_missing: false,
                            left_out_when_default: false,
                            hints: Hints::default(),
                        }]
                    }
                    fields => fields_of(fields, field_names, &owner)?,
                };
                variants.push(Variant {
                    wire,
                    docs: docs_of(&variant.attrs),
                    fields,
                    is_other: own.other,
                    hints: hints_of(&variant.attrs, &OF_A_VARIANT).map_err(at)?,
                    rust: name,
                });
            }
            let carries_fields = variants.iter().any(|variant| !variant.fields.is_empty());
            let wraps_one = |variant: &Variant| matches!(variant.fields.as_slice(), [field] if field.rust == "0");
            match serde.tag {
                Some(tag) => Shape::Union { tag, variants },
                None if carries_fields && variants.iter().all(wraps_one) => Shape::Keyed(variants),
                None if carries_fields => {
                    return unreadable(format!("{rust} has variants with fields but no tag"));
                }
                None => Shape::Names(variants),
            }
        }
        _ => return Ok(None),
    };
    if serde.transparent && !matches!(shape, Shape::Wrapper(_)) {
        return unreadable(format!("{rust} is transparent over more than one field"));
    }
    Ok(Some(TypeDef {
        module: module.to_owned(),
        docs: docs_of(attrs),
        shape,
        serializes,
        deserializes,
        refuses_unknown_fields: serde.deny_unknown_fields,
        hints: hints_of(attrs, &OF_A_TYPE).map_err(at)?,
        position: 0,
        rust,
    }))
}

/// The shape of a struct that serde writes as `into`, which has to be the
/// tuple of its fields' types, in their order, as `from` is if it is there.
fn tuple_of(into: &str, from: Option<&str>, fields: Vec<Field>) -> Read<Shape> {
    if from.is_some_and(|from| from != into) {
        return unreadable(format!("written as {into} but read from another type"));
    }
    let tuple = syn::parse_str::<Type>(into)
        .map_err(|error| Unreadable(format!("into = {into:?}: {error}")))?;
    let Type::Tuple(tuple) = tuple else {
        return unreadable(format!("written as {into}, which is no tuple"));
    };
    let types = tuple.elems.iter().map(ty_of).collect::<Read<Vec<Ty>>>()?;
    let field_types: Vec<&Ty> = fields.iter().map(|field| &field.ty).collect();
    if types.iter().collect::<Vec<_>>() != field_types {
        return unreadable(format!("written as {into}, which is not its fields"));
    }
    Ok(Shape::Tuple(fields))
}

fn read_source(path: &Path) -> Read<syn::File> {
    let source = fs::read_to_string(path)
        .map_err(|error| Unreadable(format!("{}: {error}", path.display())))?;
    syn::parse_file(&source).map_err(|error| Unreadable(format!("{}: {error}", path.display())))
}

/// The name of the struct or enum an item defines.
fn name_of(item: &Item) -> Option<String> {
    match item {
        Item::Struct(item) => Some(item.ident.to_string()),
        Item::Enum(item) => Some(item.ident.to_string()),
        _ => None,
    }
}

/// The types of `meteor-dto` that go over the wire, by their name in Rust,
/// and why each of the others that serde knows could not be read: those only
/// matter once something on the surface names them.
#[derive(Default)]
pub struct Types {
    pub read: BTreeMap<String, TypeDef>,
    pub unreadable: BTreeMap<String, String>,
}

fn types_below(dir: &Path, prefix: &str, types: &mut Types) -> Read<()> {
    let entries =
        fs::read_dir(dir).map_err(|error| Unreadable(format!("{}: {error}", dir.display())))?;
    let mut paths: Vec<_> = entries.flatten().map(|entry| entry.path()).collect();
    paths.sort();
    for path in paths {
        let Some(stem) = path.file_stem().and_then(|stem| stem.to_str()) else {
            continue;
        };
        if path.is_dir() {
            types_below(&path, &format!("{prefix}{stem}/"), types)?;
        } else if path.extension().is_some_and(|extension| extension == "rs") {
            let module = format!("{prefix}{stem}");
            for item in &read_source(&path)?.items {
                match type_of(item, &module) {
                    Ok(None) => {}
                    Ok(Some(mut read)) => {
                        read.position = types.read.len();
                        if let Some(first) = types.read.insert(read.rust.clone(), read) {
                            return unreadable(format!("two types are named {}", first.rust));
                        }
                    }
                    Err(error) => {
                        if let Some(name) = name_of(item) {
                            types.unreadable.insert(name, error.0);
                        }
                    }
                }
            }
        }
    }
    Ok(())
}

pub fn types(dto_src: &Path) -> Read<Types> {
    let mut types = Types::default();
    types_below(dto_src, "", &mut types)?;
    Ok(types)
}

#[derive(Clone, Debug)]
pub struct Command {
    pub name: String,
    pub domain: String,
    pub docs: Vec<String>,
    pub args: Option<String>,
    pub answer: Ty,
    pub hints: Hints,
    /// The attributes that are a word alone, such as `payload`.
    pub flags: Vec<String>,
}

impl Command {
    pub fn is(&self, flag: &str) -> bool {
        self.flags.iter().any(|own| own == flag)
    }
}

#[derive(Clone, Debug)]
pub struct Event {
    pub name: String,
    pub variant: String,
    /// The enum it is a variant of, which says whose event it is.
    pub of: String,
    pub docs: Vec<String>,
    pub payload: Ty,
    pub hints: Hints,
}

/// The token stream of each `name! { ... }` in a file.
fn invocations(path: &Path, name: &str) -> Read<Vec<TokenStream>> {
    let mut found = Vec::new();
    for item in read_source(path)?.items {
        if let Item::Macro(item) = item
            && path_name(&item.mac.path) == name
        {
            found.push(item.mac.tokens);
        }
    }
    Ok(found)
}

struct CommandList(Vec<Command>);

impl syn::parse::Parse for CommandList {
    fn parse(input: syn::parse::ParseStream<'_>) -> syn::Result<Self> {
        let mut commands = Vec::new();
        while !input.is_empty() {
            let domain: syn::Ident = input.parse()?;
            let body;
            syn::braced!(body in input);
            while !body.is_empty() {
                let attrs = body.call(Attribute::parse_outer)?;
                let name: syn::Ident = body.parse()?;
                let args;
                syn::parenthesized!(args in body);
                let args = if args.is_empty() {
                    None
                } else {
                    Some(args.parse::<Type>()?)
                };
                let answer = if body.peek(Token![->]) {
                    body.parse::<Token![->]>()?;
                    Some(body.parse::<Type>()?)
                } else {
                    None
                };
                body.parse::<Token![;]>()?;
                let failed = |error: Unreadable| syn::Error::new(name.span(), error.to_string());
                let args = args.map(|args| ty_of(&args)).transpose().map_err(failed)?;
                let args = match args {
                    None => None,
                    Some(Ty::Named(args)) => Some(args),
                    Some(_) => return Err(syn::Error::new(name.span(), "arguments are a struct")),
                };
                let answer = answer.map(|answer| ty_of(&answer)).transpose();
                let mut flags = Vec::new();
                for attr in &attrs {
                    if let Meta::Path(path) = &attr.meta {
                        flags.push(path_name(path));
                    }
                }
                commands.push(Command {
                    name: name.to_string(),
                    domain: domain.to_string(),
                    docs: docs_of(&attrs),
                    args,
                    answer: answer.map_err(failed)?.unwrap_or(Ty::Unit),
                    hints: hints_of(&attrs, &OF_A_COMMAND).map_err(failed)?,
                    flags,
                });
            }
        }
        Ok(Self(commands))
    }
}

/// The commands of `commands! { ... }` in the table, in its order.
pub fn commands(table: &Path) -> Read<Vec<Command>> {
    let mut commands = Vec::new();
    for tokens in invocations(table, "commands")? {
        let list: CommandList = syn::parse2(tokens)
            .map_err(|error| Unreadable(format!("{}: {error}", table.display())))?;
        commands.extend(list.0);
    }
    if commands.is_empty() {
        return unreadable(format!("{} lists no command", table.display()));
    }
    Ok(commands)
}

struct EventList(Vec<Event>);

impl syn::parse::Parse for EventList {
    fn parse(input: syn::parse::ParseStream<'_>) -> syn::Result<Self> {
        input.call(Attribute::parse_outer)?;
        let of: syn::Ident = input.parse()?;
        let body;
        syn::braced!(body in input);
        let mut events = Vec::new();
        while !body.is_empty() {
            let attrs = body.call(Attribute::parse_outer)?;
            let variant: syn::Ident = body.parse()?;
            let payload;
            syn::parenthesized!(payload in body);
            let payload: Type = payload.parse()?;
            body.parse::<Token![=]>()?;
            let name: syn::LitStr = body.parse()?;
            body.parse::<Token![,]>()?;
            let failed = |error: Unreadable| syn::Error::new(variant.span(), error.to_string());
            events.push(Event {
                name: name.value(),
                variant: variant.to_string(),
                of: of.to_string(),
                docs: docs_of(&attrs),
                payload: ty_of(&payload).map_err(failed)?,
                hints: hints_of(&attrs, &OF_AN_EVENT).map_err(failed)?,
            });
        }
        Ok(Self(events))
    }
}

/// The events of every `events! { ... }` in the files, in their order.
pub fn events(lists: &[&Path]) -> Read<Vec<Event>> {
    let mut events = Vec::new();
    for path in lists {
        let found = invocations(path, "events")?;
        if found.is_empty() {
            return unreadable(format!("{} lists no event", path.display()));
        }
        for tokens in found {
            let list: EventList = syn::parse2(tokens)
                .map_err(|error| Unreadable(format!("{}: {error}", path.display())))?;
            events.extend(list.0);
        }
    }
    Ok(events)
}

/// Whether the tokens hold the word, at any depth.
pub fn mentions(tokens: TokenStream, word: &str) -> bool {
    tokens.into_iter().any(|token| match token {
        TokenTree::Ident(ident) => ident == word,
        TokenTree::Group(group) => mentions(group.stream(), word),
        TokenTree::Punct(_) | TokenTree::Literal(_) => false,
    })
}

#[cfg(test)]
mod tests {
    use super::{Hints, Known, OF_A_COMMAND, OF_A_FIELD, OF_A_TYPE, hints_of};

    fn hints(attributes: &str, known: &Known) -> Result<Hints, String> {
        let item: syn::ItemStruct = syn::parse_str(&format!("{attributes} struct Hinted;"))
            .map_err(|error| error.to_string())?;
        hints_of(&item.attrs, known).map_err(|error| error.0)
    }

    #[test]
    fn hints_read_as_they_are_written() -> Result<(), String> {
        let command = hints(
            r#"#[dart(name = "open", positional(room_id, event_id), rename(room_id = "room"))]
               #[dart(nullable_answer, omit(limit), default(count = "20"))]"#,
            &OF_A_COMMAND,
        )?;
        assert_eq!(command.value("name"), Some("open"));
        assert!(command.has("nullable_answer"));
        let positional: Vec<_> = command.list("positional").iter().collect();
        assert_eq!(
            positional,
            [
                &("room_id".to_owned(), None),
                &("event_id".to_owned(), None)
            ]
        );
        assert_eq!(
            command.list("rename"),
            [("room_id".to_owned(), Some("room".to_owned()))]
        );
        assert_eq!(command.list("omit"), [("limit".to_owned(), None)]);
        Ok(())
    }

    #[test]
    fn an_entry_that_lacks_its_value_or_has_one_it_cannot_have_is_refused() {
        for wrong in [
            "#[dart(rename(room_id))]",
            "#[dart(default(room_id))]",
            r#"#[dart(positional(room_id = "room"))]"#,
            r#"#[dart(omit(room_id = "room"))]"#,
        ] {
            assert!(hints(wrong, &OF_A_COMMAND).is_err(), "{wrong}");
        }
        assert!(hints("#[dart(constants(none))]", &OF_A_TYPE).is_err());
        assert!(hints(r#"#[dart(constants(none = "X()"))]"#, &OF_A_TYPE).is_ok());
    }

    #[test]
    fn what_is_said_twice_is_refused() {
        for twice in [
            r#"#[dart(rename(room_id = "a", room_id = "b"))]"#,
            "#[dart(positional(room_id, room_id))]",
            "#[dart(omit(limit, limit))]",
            "#[dart(nullable_answer, nullable_answer)]",
            "#[dart(nullable_answer)] #[dart(nullable_answer)]",
            "#[dart(omit(limit))] #[dart(omit(count))]",
            r#"#[dart(name = "a")] #[dart(name = "b")]"#,
        ] {
            assert!(hints(twice, &OF_A_COMMAND).is_err(), "{twice}");
        }
        assert!(hints("#[dart(lenient, lenient)]", &OF_A_FIELD).is_err());
    }

    #[test]
    fn a_hint_of_the_wrong_kind_or_place_is_refused() {
        assert!(hints("#[dart(name)]", &OF_A_COMMAND).is_err());
        assert!(hints(r#"#[dart(nullable_answer = "yes")]"#, &OF_A_COMMAND).is_err());
        assert!(hints("#[dart(lenient)]", &OF_A_COMMAND).is_err());
        assert!(hints("#[dart(positional(room_id))]", &OF_A_FIELD).is_err());
    }
}
