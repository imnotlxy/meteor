//! The quote of the message replied to, which replies used to start their
//! body with for clients that showed no replies. It is no part of what the
//! reply says, so nothing showing a reply shows it.
//!
//! Being a reply does not mean the body starts with one: replies carry none
//! any more, and whoever replies may start with a quote of their own. So the
//! quote is only taken for the fallback when it names who is quoted the way
//! the fallback did, by a Matrix user ID.

use ruma::{UserId, events::room::message::sanitize::remove_plain_reply_fallback};

/// Whether `body` starts as the fallback of a reply does: `> <@user:server>`,
/// or `> * <@user:server>` when it quotes an emote.
fn starts_with_reply_quote(body: &str) -> bool {
    let first_line = body.split('\n').next().unwrap_or(body);
    let Some(quoted) = first_line.strip_prefix("> ") else {
        return false;
    };
    let quoted = quoted.strip_prefix("* ").unwrap_or(quoted);
    quoted
        .strip_prefix('<')
        .and_then(|rest| rest.split_once('>'))
        .is_some_and(|(sender, _)| sender.starts_with('@') && UserId::parse(sender).is_ok())
}

/// The plain `body` of a reply without the quote it starts with, if it
/// starts with one.
pub fn without_plain_reply_quote(body: &str) -> &str {
    if starts_with_reply_quote(body) {
        remove_plain_reply_fallback(body)
    } else {
        body
    }
}

#[cfg(test)]
mod tests {
    use super::without_plain_reply_quote;

    #[test]
    fn the_quote_of_a_user_goes() {
        for (body, shown) in [
            ("> <@alice:localhost> earlier\n\nlater", "later"),
            ("> <@alice:localhost> one\n> two\n\nlater", "later"),
            ("> * <@alice:localhost> waves\n\nlater", "later"),
            ("> <@alice:example.org:8448> earlier\nlater", "later"),
            (
                "> <@Alice=41:localhost> earlier\n\nlater\nand more",
                "later\nand more",
            ),
        ] {
            assert_eq!(without_plain_reply_quote(body), shown, "{body}");
        }
    }

    #[test]
    fn a_quote_that_names_no_user_stays() {
        for body in [
            "> <button> is the tag I mean\nkeep this line",
            "> * <li> items\nkeep this line",
            "> <@alice> earlier\n\nlater",
            "> <alice:localhost> earlier\n\nlater",
            "> <@alice:localhost earlier\n\nlater",
            "> <\n@alice:localhost> earlier\n\nlater",
            "> quoted by hand\n\nlater",
            ">  <@alice:localhost> earlier\n\nlater",
            "<@alice:localhost> earlier\n\nlater",
            "> <@alice:localhost> all there is",
            "",
        ] {
            assert_eq!(without_plain_reply_quote(body), body, "{body}");
        }
    }
}
