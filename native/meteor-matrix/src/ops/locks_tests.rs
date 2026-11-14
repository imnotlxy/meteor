use super::*;
use futures_util::FutureExt;

fn is_ready(turn: &Turn) -> bool {
    turn.wait().now_or_never().is_some()
}

#[test]
fn a_turn_comes_once_every_earlier_one_is_over() {
    let order = IssueOrder::default();
    let first = order.take_turn();
    let second = order.take_turn();
    let third = order.take_turn();

    assert!(is_ready(&first));
    assert!(!is_ready(&second));
    assert!(!is_ready(&third));

    drop(first);
    assert!(is_ready(&second));
    assert!(!is_ready(&third));
}

#[test]
fn a_turn_given_up_before_it_came_holds_nobody_back() {
    let order = IssueOrder::default();
    let first = order.take_turn();
    let second = order.take_turn();
    let third = order.take_turn();

    drop(second);
    assert!(!is_ready(&third));
    drop(first);
    assert!(is_ready(&third));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_waiting_turn_goes_as_soon_as_the_one_before_ends() {
    let order = IssueOrder::default();
    let first = order.take_turn();
    let second = order.take_turn();

    let waiting = tokio::spawn(async move { second.wait().await });
    tokio::task::yield_now().await;
    assert!(!waiting.is_finished());
    drop(first);

    assert!(waiting.await.is_ok());
}
