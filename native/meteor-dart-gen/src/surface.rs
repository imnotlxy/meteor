//! The whole surface between Rust and Dart, and which of its types Dart gets
//! a generated model for.

use crate::rust::{self, Command, Event, Read, Shape, Ty, TypeDef, Unreadable};
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

/// Whether the types Dart still writes by hand are left to it.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Externals {
    /// As the app is built: a type marked `external` is not generated.
    Kept,
    /// Every type is generated, to see that the generator can express it.
    Generated,
}

pub struct Surface {
    pub types: BTreeMap<String, TypeDef>,
    /// Why the types that could not be read could not.
    unreadable: BTreeMap<String, String>,
    pub commands: Vec<Command>,
    pub events: Vec<Event>,
    /// The Rust names of the types a model is generated for, in the order of
    /// their files and of each file.
    pub generated: Vec<String>,
    externals: Externals,
}

impl Surface {
    /// Reads the surface from the checkout at `root`.
    pub fn read(root: &Path, externals: Externals) -> Read<Self> {
        let types = rust::types(&root.join("native/meteor-dto/src"))?;
        let commands = rust::commands(&root.join("native/hub/src/ffi/commands/table.rs"))?;
        let events = rust::events(&[
            &root.join("native/meteor-matrix/src/accounts/events.rs"),
            &root.join("native/hub/src/ffi/events.rs"),
        ])?;
        let mut surface = Self {
            types: types.read,
            unreadable: types.unreadable,
            commands,
            events,
            generated: Vec::new(),
            externals,
        };
        surface.generated = surface.reachable()?;
        Ok(surface)
    }

    pub fn type_of(&self, rust: &str) -> Read<&TypeDef> {
        self.types
            .get(rust)
            .ok_or_else(|| match self.unreadable.get(rust) {
                Some(why) => Unreadable(why.clone()),
                None => Unreadable(format!(
                    "{rust} is on the surface but not a type of meteor-dto"
                )),
            })
    }

    /// Whether Dart writes the type by hand.
    pub fn is_external(&self, def: &TypeDef) -> bool {
        self.externals == Externals::Kept && def.hints.value("external").is_some()
    }

    /// The name of the type's class or enum in Dart.
    pub fn dart_name(&self, rust: &str) -> Read<String> {
        let def = self.type_of(rust)?;
        Ok(match def.hints.value("name") {
            Some(name) => name.to_owned(),
            None => rust.strip_suffix("Data").unwrap_or(rust).to_owned(),
        })
    }

    /// The library the type's Dart is in, below `lib/`.
    pub fn library_of(&self, def: &TypeDef) -> String {
        match def.hints.value("external") {
            Some(file) if self.externals == Externals::Kept => file.to_owned(),
            _ => format!("models/generated/{}.g.dart", def.module.replace('/', "_")),
        }
    }

    /// The fields of an argument struct as one flat list, with those of the
    /// structs it flattens in their place.
    pub fn flat_fields(&self, args: &str) -> Read<Vec<&rust::Field>> {
        let def = self.type_of(args)?;
        let Shape::Struct(fields) = &def.shape else {
            return Err(Unreadable(format!("{args} is no struct")));
        };
        let mut flat = Vec::new();
        for field in fields {
            match (&field.ty, field.flatten) {
                (Ty::Named(inner), true) => flat.extend(self.flat_fields(inner)?),
                (_, true) => {
                    return Err(Unreadable(format!(
                        "{args}.{} flattens something unnamed",
                        field.rust
                    )));
                }
                (_, false) => flat.push(field),
            }
        }
        Ok(flat)
    }

    fn reachable(&self) -> Read<Vec<String>> {
        let mut pending: Vec<String> = Vec::new();
        for command in self
            .commands
            .iter()
            .filter(|command| !command.is("headless"))
        {
            if let Some(args) = &command.args {
                for field in self.flat_fields(args)? {
                    pending.extend(field.ty.named().map(str::to_owned));
                }
            }
            pending.extend(command.answer.named().map(str::to_owned));
        }
        // What a hand-written stream reads is for it to import.
        for event in self
            .events
            .iter()
            .filter(|event| !event.hints.has("manual"))
        {
            pending.extend(event.payload.named().map(str::to_owned));
        }
        for def in self.types.values().filter(|def| def.hints.has("root")) {
            pending.push(def.rust.clone());
        }
        let mut reached = BTreeSet::new();
        while let Some(name) = pending.pop() {
            let def = self.type_of(&name)?;
            if self.is_external(def) || !reached.insert(name) {
                continue;
            }
            let fields: Vec<&rust::Field> = match &def.shape {
                Shape::Struct(fields) | Shape::Tuple(fields) => fields.iter().collect(),
                Shape::Union { variants, .. } | Shape::Keyed(variants) => variants
                    .iter()
                    .flat_map(|variant| &variant.fields)
                    .collect(),
                Shape::Names(_) => Vec::new(),
                Shape::Wrapper(inner) => {
                    pending.extend(inner.named().map(str::to_owned));
                    Vec::new()
                }
            };
            for field in fields.into_iter().filter(|field| !field.hints.has("skip")) {
                pending.extend(field.ty.named().map(str::to_owned));
            }
        }
        let mut generated: Vec<_> = reached.into_iter().collect();
        generated.sort_by_key(|name| self.types.get(name).map(|def| def.position));
        Ok(generated)
    }
}
