//! What a test sets up for the code it drives: pauses, clocks, stand-ins and
//! records of what it did. Each test runtime (see [`super::scoped`]) has a
//! scope of its own, which every thread of the runtime is in, so tests that
//! run side by side in one process never see what another set up. A thread
//! outside of any runtime, such as a plain test's, gets a scope of its own
//! the first time it asks. A thread the code under test starts for itself,
//! such as the writer of a store, enters the scope of the thread that
//! started it.

use std::{
    any::{Any, TypeId},
    cell::RefCell,
    collections::HashMap,
    sync::{Arc, Mutex, OnceLock, PoisonError},
};

#[derive(Default)]
pub struct Scope {
    parts: Mutex<HashMap<TypeId, Arc<dyn Any + Send + Sync>>>,
    entering: OnceLock<fn(&Arc<Scope>)>,
}

thread_local! {
    static CURRENT: RefCell<Option<Arc<Scope>>> = const { RefCell::new(None) };
}

impl Scope {
    /// What a module keeps in this scope, as it starts out.
    pub fn part<T: Default + Send + Sync + 'static>(&self) -> Arc<T> {
        let mut parts = self.parts.lock().unwrap_or_else(PoisonError::into_inner);
        let part = parts
            .entry(TypeId::of::<T>())
            .or_insert_with(|| Arc::new(T::default()))
            .clone();
        drop(parts);
        match part.downcast() {
            Ok(part) => part,
            Err(_) => unreachable!("a part is filed under its own type"),
        }
    }

    /// Has every thread that enters this scope from now on set up what
    /// `entered` sets up, such as counts a crate keeps per thread. The first
    /// crate to ask is the one whose tests these are.
    pub fn on_entering(&self, entered: fn(&Arc<Scope>)) {
        let _ = self.entering.set(entered);
    }
}

/// Puts this thread in `scope`.
pub fn enter(scope: &Arc<Scope>) {
    CURRENT.with_borrow_mut(|current| *current = Some(scope.clone()));
    if let Some(entered) = scope.entering.get() {
        entered(scope);
    }
}

/// The scope of this thread.
pub fn current() -> Arc<Scope> {
    if let Some(scope) = CURRENT.with_borrow(Clone::clone) {
        return scope;
    }
    let scope = Arc::default();
    enter(&scope);
    scope
}

/// [`Scope::part`] of this thread's scope.
pub fn part<T: Default + Send + Sync + 'static>() -> Arc<T> {
    current().part()
}
