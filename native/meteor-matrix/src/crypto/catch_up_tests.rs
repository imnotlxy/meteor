use super::CatchUp;
use std::{future::Future, pin::pin, task::Poll};

async fn is_done(future: impl Future<Output = ()>) -> bool {
    let mut future = pin!(future);
    std::future::poll_fn(|context| Poll::Ready(future.as_mut().poll(context).is_ready())).await
}

#[tokio::test]
async fn nobody_waits_while_the_connection_is_out_of_reach() {
    let catch_up = CatchUp::new();

    assert!(is_done(catch_up.settled()).await);
    assert_eq!(catch_up.wanted(), None);
}

#[tokio::test]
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
    catch_up.answer(covered);

    assert!(is_done(first).await);
    assert!(is_done(second).await);
    assert_eq!(catch_up.wanted(), None);
}

#[tokio::test]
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

    catch_up.answer(covered);

    assert!(is_done(first).await);
    assert!(!is_done(second.as_mut()).await);
    assert!(catch_up.wanted().is_some());
}

#[tokio::test]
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
