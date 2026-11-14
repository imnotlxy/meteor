//! The runtime tests run on, named in `#[tokio::test(crate = ...)]`: tokio's,
//! with all its threads, the one that blocks on the test included, in a
//! [`Scope`](super::scope::Scope) of their own.

pub use tokio::pin;

pub mod runtime {
    use super::super::scope::{self, Scope};
    use std::{future::Future, io, marker::PhantomData, sync::Arc};

    /// What a crate sets up on each thread that enters a scope, beyond the
    /// scope itself.
    pub trait OnEntering: 'static {
        fn entered(scope: &Arc<Scope>);
    }

    impl OnEntering for () {
        fn entered(_scope: &Arc<Scope>) {}
    }

    /// The builder of tests that need nothing on top of the scope.
    pub type Builder = ScopedBuilder<()>;

    pub struct ScopedBuilder<E>(tokio::runtime::Builder, PhantomData<E>);

    impl<E: OnEntering> ScopedBuilder<E> {
        pub fn new_current_thread() -> Self {
            Self(tokio::runtime::Builder::new_current_thread(), PhantomData)
        }

        pub fn new_multi_thread() -> Self {
            Self(tokio::runtime::Builder::new_multi_thread(), PhantomData)
        }

        pub fn start_paused(mut self, paused: bool) -> Self {
            self.0.start_paused(paused);
            self
        }

        pub fn enable_all(mut self) -> Self {
            self.0.enable_all();
            self
        }

        pub fn build(mut self) -> io::Result<Runtime<E>> {
            let scope = Arc::<Scope>::default();
            scope.on_entering(E::entered);
            let threads_scope = scope.clone();
            let runtime = self
                .0
                .on_thread_start(move || scope::enter(&threads_scope))
                .build()?;
            Ok(Runtime {
                runtime,
                scope,
                entering: PhantomData,
            })
        }
    }

    pub struct Runtime<E> {
        runtime: tokio::runtime::Runtime,
        scope: Arc<Scope>,
        entering: PhantomData<E>,
    }

    impl<E: OnEntering> Runtime<E> {
        pub fn block_on<F: Future>(&self, future: F) -> F::Output {
            scope::enter(&self.scope);
            self.runtime.block_on(future)
        }
    }
}
