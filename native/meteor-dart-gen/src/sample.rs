//! Makes up values of the types of the surface, for the tests that hold
//! what reads them to how it says it reads them.

use crate::rust::{Field, Read, Shape, Ty, Unreadable};
use crate::surface::Surface;
use serde_json::{Map, Value, json};

/// The key [`Surface::samples_with_an_unknown_key`] adds.
pub const UNKNOWN_KEY: &str = "noSuchKey";

/// A sample in one of whose objects is a key nothing knows.
pub struct WithAnUnknownKey {
    pub value: Value,
    /// The Rust type whose object got the key.
    pub of: String,
}

struct Sampler<'a> {
    surface: &'a Surface,
    pick: usize,
    /// The types the value being made is inside of.
    within: Vec<&'a str>,
    /// Whether what may be left out is: nothing where there may be nothing,
    /// and no item in a list.
    bare: bool,
    /// Which object, counted as they are made, gets the unknown key.
    marks: Option<usize>,
    objects: usize,
    marked: Option<String>,
}

impl<'a> Sampler<'a> {
    fn value(&mut self, ty: &'a Ty) -> Read<Value> {
        Ok(match ty {
            Ty::Unit | Ty::Bytes => {
                return Err(Unreadable("something without a value has no sample".into()));
            }
            Ty::Bool => json!(true),
            Ty::Int => json!(1),
            Ty::Double => json!(1.5),
            Ty::Text => json!("text"),
            // Anything goes there, so it is no object with keys of its own.
            Ty::Json => json!("json"),
            Ty::Option(_) if self.bare => Value::Null,
            Ty::List(_) if self.bare => json!([]),
            Ty::Option(inner) => match inner.named() {
                Some(name) if self.within.contains(&name) => Value::Null,
                _ => self.value(inner)?,
            },
            Ty::List(inner) => match inner.named() {
                Some(name) if self.within.contains(&name) => json!([]),
                _ => json!([self.value(inner)?]),
            },
            Ty::Named(name) => {
                let holds_itself = self.within.contains(&name.as_str());
                self.within.push(name);
                let value = self.named(name, holds_itself)?;
                self.within.pop();
                value
            }
        })
    }

    /// A value of the type. One that is inside a value of the same type
    /// has to be of a variant that ends there.
    fn named(&mut self, name: &'a str, holds_itself: bool) -> Read<Value> {
        let surface = self.surface;
        let endless = || Unreadable(format!("{name} holds itself without an end"));
        Ok(match &surface.type_of(name)?.shape {
            Shape::Struct(_) | Shape::Tuple(_) if holds_itself => return Err(endless()),
            Shape::Union { tag, variants } if holds_itself => {
                let ends = |variant: &&crate::rust::Variant| {
                    let mut named = named_in(&variant.fields);
                    !named.any(|inner| self.within.contains(&inner))
                };
                let variant = variants.iter().find(ends).ok_or_else(endless)?;
                let mut object = self.object(name);
                object.insert(tag.clone(), json!(variant.wire));
                self.fields(&variant.fields, &mut object)?;
                Value::Object(object)
            }
            Shape::Struct(fields) => {
                let mut object = self.object(name);
                self.fields(fields, &mut object)?;
                Value::Object(object)
            }
            Shape::Names(variants) => match variants.get(self.pick % variants.len().max(1)) {
                Some(variant) => json!(variant.wire),
                None => return Err(Unreadable(format!("{name} has no variant"))),
            },
            Shape::Union { tag, variants } => {
                let Some(variant) = variants.get(self.pick % variants.len().max(1)) else {
                    return Err(Unreadable(format!("{name} has no variant")));
                };
                let mut object = self.object(name);
                object.insert(tag.clone(), json!(variant.wire));
                self.fields(&variant.fields, &mut object)?;
                Value::Object(object)
            }
            Shape::Wrapper(inner) => self.value(inner)?,
            Shape::Tuple(fields) => {
                let mut items = Vec::new();
                for field in fields {
                    items.push(self.value(&field.ty)?);
                }
                Value::Array(items)
            }
            Shape::Keyed(variants) => {
                // Inside a value of its own type, the pick could go on
                // without an end; a variant that holds itself in a list ends
                // there, as the list is empty.
                let fitting: Vec<&crate::rust::Variant> = variants
                    .iter()
                    .filter(|variant| {
                        !holds_itself
                            || variant.fields.iter().all(|field| {
                                matches!(field.ty, Ty::List(_) | Ty::Option(_))
                                    || field
                                        .ty
                                        .named()
                                        .is_none_or(|inner| !self.within.contains(&inner))
                            })
                    })
                    .collect();
                let Some(variant) = fitting.get(self.pick % fitting.len().max(1)) else {
                    return Err(endless());
                };
                let mut object = Map::new();
                self.fields(&variant.fields, &mut object)?;
                Value::Object(object)
            }
        })
    }

    /// A new object of the type, with the unknown key if it is its turn.
    fn object(&mut self, of: &str) -> Map<String, Value> {
        let mut object = Map::new();
        if self.marks == Some(self.objects) {
            object.insert(UNKNOWN_KEY.to_owned(), json!(1));
            self.marked = Some(of.to_owned());
        }
        self.objects += 1;
        object
    }

    fn fields(&mut self, fields: &'a [Field], object: &mut Map<String, Value>) -> Read<()> {
        let surface = self.surface;
        for field in fields {
            if !field.flatten {
                let value = self.value(&field.ty)?;
                object.insert(field.wire.clone(), value);
                continue;
            }
            // Its fields are those of the object it is in, which is the one
            // an unknown key is in as well.
            let flattened = match &field.ty {
                Ty::Named(name) => match &surface.type_of(name)?.shape {
                    Shape::Struct(flattened) => Some(flattened),
                    _ => None,
                },
                _ => None,
            };
            let Some(flattened) = flattened else {
                return Err(Unreadable(format!("{} flattens no struct", field.rust)));
            };
            self.fields(flattened, object)?;
        }
        Ok(())
    }
}

impl Surface {
    fn sampler(&self, pick: usize, marks: Option<usize>) -> Sampler<'_> {
        Sampler {
            surface: self,
            pick,
            bare: false,
            within: Vec::new(),
            marks,
            objects: 0,
            marked: None,
        }
    }

    /// A value Rust reads as the type and writes it as, with every field
    /// set. Where an enum has a choice, `pick` takes it: the samples of the
    /// picks below [`Self::picks_of`] hold every variant at least once.
    pub fn sample(&self, ty: &Ty, pick: usize) -> Read<Value> {
        self.sampler(pick, None).value(ty)
    }

    /// Like [`Self::sample`], with nothing where there may be nothing and no
    /// item in any list.
    pub fn bare_sample(&self, ty: &Ty, pick: usize) -> Read<Value> {
        let mut sampler = self.sampler(pick, None);
        sampler.bare = true;
        sampler.value(ty)
    }

    /// The sample of the pick, once for each object in it, with a key in
    /// that object that nothing knows.
    pub fn samples_with_an_unknown_key(&self, ty: &Ty, pick: usize) -> Read<Vec<WithAnUnknownKey>> {
        let mut samples = Vec::new();
        loop {
            let mut sampler = self.sampler(pick, Some(samples.len()));
            let value = sampler.value(ty)?;
            match sampler.marked {
                Some(of) => samples.push(WithAnUnknownKey { value, of }),
                None => return Ok(samples),
            }
        }
    }

    /// How many picks it takes for the samples of the type to show every
    /// variant of every enum in it.
    pub fn picks_of(&self, ty: &Ty) -> Read<usize> {
        let mut most = 1;
        let mut pending: Vec<&str> = ty.named().into_iter().collect();
        let mut seen = Vec::new();
        while let Some(name) = pending.pop() {
            if seen.contains(&name) {
                continue;
            }
            seen.push(name);
            match &self.type_of(name)?.shape {
                Shape::Struct(fields) | Shape::Tuple(fields) => pending.extend(named_in(fields)),
                Shape::Names(variants) => most = most.max(variants.len()),
                Shape::Union { variants, .. } | Shape::Keyed(variants) => {
                    most = most.max(variants.len());
                    for variant in variants {
                        pending.extend(named_in(&variant.fields));
                    }
                }
                Shape::Wrapper(inner) => pending.extend(inner.named()),
            }
        }
        Ok(most)
    }
}

fn named_in(fields: &[Field]) -> impl Iterator<Item = &str> {
    fields.iter().filter_map(|field| field.ty.named())
}
