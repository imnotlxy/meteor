//! What holds of the surface whatever Dart is committed.

use meteor_dart_gen::rust::{Shape, Ty};
use meteor_dart_gen::{Externals, GENERATED_DIRS, Surface, same_code, string_literals};
use std::collections::BTreeSet;
use std::error::Error;
use std::fs;
use std::path::{Path, PathBuf};

fn checkout() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")
}

/// With `Externals::Generated` nothing is left to a class written by hand,
/// so this is where a shape the generator cannot express shows.
#[test]
fn every_type_of_the_surface_can_be_generated() -> Result<(), Box<dyn Error>> {
    let surface = Surface::read(&checkout(), Externals::Generated)?;
    assert!(!surface.generate()?.is_empty());
    Ok(())
}

/// The types a command's arguments are made of, at any depth.
fn argument_types(surface: &Surface, args: &str, found: &mut BTreeSet<String>) {
    if !found.insert(args.to_owned()) {
        return;
    }
    let Some(def) = surface.types.get(args) else {
        return;
    };
    let fields: Vec<&Ty> = match &def.shape {
        Shape::Struct(fields) | Shape::Tuple(fields) => {
            fields.iter().map(|field| &field.ty).collect()
        }
        Shape::Union { variants, .. } | Shape::Keyed(variants) => variants
            .iter()
            .flat_map(|variant| variant.fields.iter().map(|field| &field.ty))
            .collect(),
        Shape::Names(_) | Shape::Wrapper(_) => Vec::new(),
    };
    for name in fields.into_iter().filter_map(Ty::named) {
        argument_types(surface, name, found);
    }
}

/// What Rust also stores, and reads back from what a newer version of the app
/// may have written.
const STORED_TOO: &[&str] = &[
    "ComposerDraftData",
    "ComposerDraftTargetData",
    "ImagePackImageData",
];

#[test]
fn every_argument_struct_refuses_a_field_it_does_not_know() -> Result<(), Box<dyn Error>> {
    let surface = Surface::read(&checkout(), Externals::Kept)?;
    let mut argument_structs = BTreeSet::new();
    for command in &surface.commands {
        if let Some(args) = &command.args {
            argument_types(&surface, args, &mut argument_structs);
        }
    }
    let lenient: Vec<_> = argument_structs
        .iter()
        .filter_map(|name| surface.types.get(name))
        .filter(|def| matches!(def.shape, Shape::Struct(_) | Shape::Union { .. }))
        .filter(|def| !def.refuses_unknown_fields)
        .map(|def| def.rust.as_str())
        .filter(|name| !STORED_TOO.contains(name))
        .collect();
    assert_eq!(
        lenient,
        Vec::<&str>::new(),
        "add #[serde(deny_unknown_fields)], so that nothing Dart sends is dropped unseen"
    );
    Ok(())
}

#[test]
fn layout_alone_is_no_difference() {
    let written = "f(a, b, {c: 1, }); [x, ]";
    let formatted = "f(\n  a,\n  b,\n  {c: 1},\n);\n[x]";
    assert!(same_code(written, formatted));
    assert!(!same_code(written, "f(a, b, {c: 2}); [x]"));
    assert!(!same_code("f(a, b)", "f(a)"));
}

fn dart_below(dir: &Path, found: &mut Vec<PathBuf>) -> std::io::Result<()> {
    for entry in fs::read_dir(dir)? {
        let path = entry?.path();
        if path.is_dir() {
            dart_below(&path, found)?;
        } else if path
            .extension()
            .is_some_and(|extension| extension == "dart")
        {
            found.push(path);
        }
    }
    Ok(())
}

/// Strings of `lib` that read as the name of a command or an event and are
/// something else, by their file below the checkout.
const NOT_A_NAME_OF_THE_SURFACE: &[(&str, &str)] = &[];

/// What is generated takes the names from Rust. A name written out by hand
/// is held to nothing: misspelt, it hears no event and fails no test.
#[test]
fn lib_writes_out_no_name_of_a_command_or_an_event() -> Result<(), Box<dyn Error>> {
    let surface = Surface::read(&checkout(), Externals::Kept)?;
    let mut names: BTreeSet<&str> = surface.events.iter().map(|event| &*event.name).collect();
    names.extend(surface.commands.iter().map(|command| &*command.name));
    let mut sources = Vec::new();
    dart_below(&checkout().join("lib"), &mut sources)?;
    sources.sort();
    let mut written_out = Vec::new();
    for path in sources {
        let relative = path
            .strip_prefix(checkout())?
            .to_string_lossy()
            .replace('\\', "/");
        if GENERATED_DIRS.iter().any(|dir| relative.starts_with(dir)) {
            continue;
        }
        let source = fs::read_to_string(&path)?;
        for literal in string_literals(&source) {
            if names.contains(literal) {
                written_out.push((relative.clone(), literal.to_owned()));
            }
        }
    }
    let written_out: Vec<_> = written_out
        .iter()
        .map(|(path, name)| (path.as_str(), name.as_str()))
        .collect();
    assert_eq!(
        written_out, NOT_A_NAME_OF_THE_SURFACE,
        "take the name of an event from HubEventNames, and call a command through its generated method"
    );
    Ok(())
}

/// `List.unmodifiable` copies what it is given, so a list made for it alone
/// would be a second one.
#[test]
fn a_list_that_cannot_be_changed_is_made_once() -> Result<(), Box<dyn Error>> {
    let surface = Surface::read(&checkout(), Externals::Kept)?;
    let mut wrapped = 0;
    for (path, text) in &surface.generate()? {
        for statement in text.split(';') {
            if let Some((_, list)) = statement.split_once("List.unmodifiable(") {
                assert!(!list.contains(".toList()"), "{path}: {statement}");
                wrapped += 1;
            }
        }
    }
    assert!(wrapped > 0);
    Ok(())
}
