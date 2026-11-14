use super::CatchUp;
use std::{future::Future, pin::pin, task::Poll};

async fn is_done(future: impl Future<Output = ()>) -> bool {
    let mut future = pin!(future);
    std::future::poll_fn(|context| Poll::Ready(future.as_mut().poll(context).is_ready())).await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn nobody_waits_while_the_connection_is_out_of_reach() {
    let catch_up = CatchUp::new();

    assert!(is_done(catch_up.settled()).await);
    assert_eq!(catch_up.wanted(), None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn all_who_asked_before_a_request_share_its_answer() {
    let catch_up = CatchUp::new();
    catch_up.reachable();
    let mut first = pin!(catch_up.settled());
    let mut second = pin!(catch_up.settled());
    assert!(!is_done(first.as_mut()).await);
    assert!(!is_done(second.as_mut()).await);

    let Some(covered) = catch_up.wanted() else {
        panic!("nobody waits");
    };
    catch_up.answer(covered, true);

    assert!(is_done(first).await);
    assert!(is_done(second).await);
    assert_eq!(catch_up.wanted(), None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn who_asks_after_a_request_left_waits_for_the_next_one() {
    let catch_up = CatchUp::new();
    catch_up.reachable();
    let mut first = pin!(catch_up.settled());
    assert!(!is_done(first.as_mut()).await);
    let Some(covered) = catch_up.wanted() else {
        panic!("nobody waits");
    };
    let mut second = pin!(catch_up.settled());
    assert!(!is_done(second.as_mut()).await);

    catch_up.answer(covered, true);

    assert!(is_done(first).await);
    assert!(!is_done(second.as_mut()).await);
    assert!(catch_up.wanted().is_some());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn losing_the_connection_lets_everyone_go_and_asks_for_nothing_later() {
    let catch_up = CatchUp::new();
    catch_up.reachable();
    let mut waiting = pin!(catch_up.settled());
    assert!(!is_done(waiting.as_mut()).await);

    catch_up.unreachable();

    assert!(is_done(waiting).await);
    catch_up.reachable();
    assert_eq!(catch_up.wanted(), None);
}

fn answer_what_is_wanted(catch_up: &CatchUp, none_left: bool) {
    let Some(covered) = catch_up.wanted() else {
        panic!("nobody waits");
    };
    catch_up.answer(covered, none_left);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_queue_is_drained_once_an_answer_brings_nothing() {
    let catch_up = CatchUp::new();
    catch_up.reachable();
    let mut drained = pin!(catch_up.drained());
    assert!(!is_done(drained.as_mut()).await);

    answer_what_is_wanted(&catch_up, false);
    assert!(!is_done(drained.as_mut()).await);
    answer_what_is_wanted(&catch_up, false);
    assert!(!is_done(drained.as_mut()).await);
    answer_what_is_wanted(&catch_up, true);

    assert!(is_done(drained).await);
    assert_eq!(catch_up.wanted(), None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_empty_answer_asked_for_earlier_does_not_say_the_queue_is_drained() {
    let catch_up = CatchUp::new();
    catch_up.reachable();
    let mut settled = pin!(catch_up.settled());
    assert!(!is_done(settled.as_mut()).await);
    answer_what_is_wanted(&catch_up, true);

    let mut drained = pin!(catch_up.drained());

    assert!(!is_done(drained.as_mut()).await);
    assert!(catch_up.wanted().is_some());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn draining_waits_for_the_connection_to_come_back() {
    let catch_up = CatchUp::new();
    let mut drained = pin!(catch_up.drained());
    assert!(!is_done(drained.as_mut()).await);
    assert_eq!(catch_up.wanted(), None);

    catch_up.reachable();
    assert!(!is_done(drained.as_mut()).await);
    catch_up.unreachable();
    assert!(!is_done(drained.as_mut()).await);
    assert_eq!(catch_up.wanted(), None);
    catch_up.reachable();
    assert!(!is_done(drained.as_mut()).await);
    answer_what_is_wanted(&catch_up, true);

    assert!(is_done(drained).await);
}
