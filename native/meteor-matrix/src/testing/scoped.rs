//! The runtime tests run on, named in `#[tokio::test(crate = ...)]`:
//! `meteor_net::testing::scoped` with this crate's counts on each thread.

pub(crate) use meteor_net::testing::scoped::pin;

pub(crate) mod runtime {
    pub(crate) type Builder =
        meteor_net::testing::scoped::runtime::ScopedBuilder<super::super::scope::CountsOnEntering>;
}
