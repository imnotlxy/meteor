//! Holds Rust to what Dart asks of it: `dart_surface.json` lists every command
//! and event of `lib`, read off its syntax tree and kept equal to it by
//! `test/services/native/dart_surface_test.dart`.
//!
//! This says something is there to answer, not that it answers well: what a
//! command does is for the tests of its domain. A route is all that can go
//! missing here, as no route's handler stands in for one that isn't ported.

use super::{Call, route};
use crate::ffi::accounts::manager;
use meteor_matrix::accounts::{AccountEvent, AppEvent};
use meteor_net::RetryWatch;
use proc_macro2::{TokenStream, TokenTree};
use serde::Deserialize;
use std::{
    collections::{BTreeMap, BTreeSet},
    error::Error,
    fs,
    path::{Path, PathBuf},
};
use syn::{
    Attribute, ExprPath, ItemFn, ItemImpl, ItemMod, Macro,
    visit::{self, Visit},
};

const MANIFEST: &str = include_str!("../dart_surface.json");

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DartSurface {
    commands: Vec<String>,
    events: Vec<String>,
    /// Those of `events` nothing has to produce, with the reason.
    events_without_producer: BTreeMap<String, String>,
}

fn dart_surface() -> Result<DartSurface, serde_json::Error> {
    serde_json::from_str(MANIFEST)
}

fn without_a_route(commands: &[String]) -> Vec<&str> {
    let has_no_route = |name: &&str| {
        let call = Call {
            name,
            args: "{}",
            payload: Vec::new(),
            manager: manager(),
            issued: manager().issue(None),
            retries: RetryWatch::default(),
            push_rule_turn: None,
        };
        route(call).is_err()
    };
    commands
        .iter()
        .map(String::as_str)
        .filter(has_no_route)
        .collect()
}

fn without_a_producer<'a>(events: &'a [String], produced: &BTreeSet<String>) -> Vec<&'a str> {
    events
        .iter()
        .filter(|name| !produced.contains(*name))
        .map(String::as_str)
        .collect()
}

/// The events that code outside of tests puts together.
#[derive(Default)]
struct Producers {
    produced: BTreeSet<String>,
}

fn is_left_out(attrs: &[Attribute]) -> bool {
    attrs.iter().any(|attr| {
        let path = attr.path();
        let is_test = path
            .segments
            .last()
            .is_some_and(|last| last.ident == "test");
        let is_cfg_test = path.is_ident("cfg")
            && attr
                .parse_nested_meta(|meta| match meta.path.is_ident("test") {
                    true => Err(meta.error("the code of a test")),
                    false => Ok(()),
                })
                .is_err();
        is_test || is_cfg_test
    })
}

fn wire_name_of(event_enum: &str, variant: &str) -> Option<&'static str> {
    let variants = match event_enum {
        "AccountEvent" => AccountEvent::VARIANTS,
        "AppEvent" => AppEvent::VARIANTS,
        _ => return None,
    };
    let found = variants.iter().find(|(name, _)| *name == variant);
    found.map(|(_, wire)| *wire)
}

impl Producers {
    fn scan_tokens(&mut self, tokens: TokenStream) {
        let tokens: Vec<_> = tokens.into_iter().collect();
        for (at, token) in tokens.iter().enumerate() {
            match token {
                TokenTree::Group(group) => self.scan_tokens(group.stream()),
                TokenTree::Ident(event_enum) => {
                    let variant = tokens.get(at + 3).map(TokenTree::to_string);
                    let wire =
                        variant.and_then(|variant| wire_name_of(&event_enum.to_string(), &variant));
                    self.produced.extend(wire.map(str::to_owned));
                }
                TokenTree::Punct(_) | TokenTree::Literal(_) => {}
            }
        }
    }
}

impl<'ast> Visit<'ast> for Producers {
    fn visit_expr_path(&mut self, node: &'ast ExprPath) {
        let mut segments = node.path.segments.iter().rev();
        if let (Some(variant), Some(event_enum)) = (segments.next(), segments.next()) {
            let wire = wire_name_of(&event_enum.ident.to_string(), &variant.ident.to_string());
            self.produced.extend(wire.map(str::to_owned));
        }
        visit::visit_expr_path(self, node);
    }

    /// `tokio::select!` and the like take what no parser here can read.
    fn visit_macro(&mut self, node: &'ast Macro) {
        self.scan_tokens(node.tokens.clone());
    }

    fn visit_item_mod(&mut self, node: &'ast ItemMod) {
        if !is_left_out(&node.attrs) {
            visit::visit_item_mod(self, node);
        }
    }

    fn visit_item_fn(&mut self, node: &'ast ItemFn) {
        if !is_left_out(&node.attrs) {
            visit::visit_item_fn(self, node);
        }
    }

    fn visit_item_impl(&mut self, node: &'ast ItemImpl) {
        if !is_left_out(&node.attrs) {
            visit::visit_item_impl(self, node);
        }
    }
}

fn produced_in(code: &str) -> Result<BTreeSet<String>, syn::Error> {
    let mut producers = Producers::default();
    producers.visit_file(&syn::parse_file(code)?);
    Ok(producers.produced)
}

fn is_test_file(path: &Path) -> bool {
    let name = path.file_stem().and_then(|stem| stem.to_str());
    let in_tests = path
        .components()
        .any(|part| ["tests", "testing"].contains(&&*part.as_os_str().to_string_lossy()));
    in_tests || name.is_some_and(|name| name.ends_with("_tests") || name == "testing")
}

fn sources_below(dir: &Path, sources: &mut Vec<PathBuf>) -> std::io::Result<()> {
    for entry in fs::read_dir(dir)? {
        let path = entry?.path();
        if path.is_dir() {
            sources_below(&path, sources)?;
        } else if path.extension().is_some_and(|extension| extension == "rs") {
            sources.push(path);
        }
    }
    Ok(())
}

/// Headless builds emit nothing to Dart, so what only they do doesn't count.
fn produced_by_the_app() -> Result<BTreeSet<String>, Box<dyn Error>> {
    let hub = Path::new(env!("CARGO_MANIFEST_DIR"));
    let mut sources = Vec::new();
    sources_below(&hub.join("src"), &mut sources)?;
    sources_below(&hub.join("../meteor-matrix/src"), &mut sources)?;
    let mut produced = BTreeSet::new();
    for path in sources {
        let is_headless = path.file_stem().is_some_and(|stem| stem == "headless");
        if !is_headless && !is_test_file(&path) {
            produced.extend(produced_in(&fs::read_to_string(path)?)?);
        }
    }
    Ok(produced)
}

#[test]
fn every_command_of_dart_has_a_route() -> Result<(), serde_json::Error> {
    let surface = dart_surface()?;
    assert_eq!(without_a_route(&surface.commands), Vec::<&str>::new());
    Ok(())
}

#[test]
fn a_command_without_a_route_is_reported() {
    let commands = ["logout".to_owned(), "no_such_command".to_owned()];
    assert_eq!(without_a_route(&commands), ["no_such_command"]);
}

#[test]
fn every_event_of_dart_has_a_producer() -> Result<(), Box<dyn Error>> {
    let surface = dart_surface()?;
    let produced = produced_by_the_app()?;
    let excused = surface.events_without_producer.keys();
    assert_eq!(
        without_a_producer(&surface.events, &produced),
        excused.map(String::as_str).collect::<Vec<_>>()
    );
    Ok(())
}

#[test]
fn an_event_nothing_produces_is_reported() -> Result<(), syn::Error> {
    let produced = produced_in("fn f(sink: Sink) { sink.emit(AppEvent::SessionRestored(true)); }")?;
    let events = ["session_restored".to_owned(), "logged_out".to_owned()];
    assert_eq!(without_a_producer(&events, &produced), ["logged_out"]);
    Ok(())
}

#[test]
fn matching_on_an_event_produces_nothing() -> Result<(), syn::Error> {
    let code = "fn f(event: AppEvent) { if let AppEvent::SessionRestored(_) = event {} }";
    assert_eq!(produced_in(code)?, BTreeSet::new());
    Ok(())
}

#[test]
fn an_event_put_together_by_a_test_is_no_producer() -> Result<(), syn::Error> {
    let code = "
        #[cfg(test)] mod tests { fn f() -> AppEvent { AppEvent::SessionRestored(true) } }
        #[test] fn g() { h(AppEvent::SessionRestored(true)); }
        #[tokio::test] async fn i() { h(AppEvent::SessionRestored(true)); }
    ";
    assert_eq!(produced_in(code)?, BTreeSet::new());
    Ok(())
}

#[test]
fn an_event_handed_on_by_name_or_in_a_macro_is_produced() -> Result<(), syn::Error> {
    let by_name = "fn f(x: Option<bool>) { x.map(AppEvent::SessionRestored); }";
    let in_macro = "fn f() { spawn!(emit(AccountEvent::RoomDetailsChanged(id))); }";
    assert_eq!(
        produced_in(by_name)?,
        BTreeSet::from(["session_restored".to_owned()])
    );
    assert_eq!(
        produced_in(in_macro)?,
        BTreeSet::from(["room_details_changed".to_owned()])
    );
    Ok(())
}
