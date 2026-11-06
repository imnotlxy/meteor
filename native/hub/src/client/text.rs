//! Small helpers for text coming from users and servers.

/// `text` without surrounding whitespace, or `None` when nothing is left.
pub(in crate::client) fn trimmed_non_empty(text: Option<impl AsRef<str>>) -> Option<String> {
    let text = text?;
    let trimmed = text.as_ref().trim();
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

#[cfg(test)]
mod tests {
    use super::trimmed_non_empty;

    #[test]
    fn keeps_text_without_its_surrounding_whitespace() {
        assert_eq!(
            trimmed_non_empty(Some(" gone\tfishing \n")),
            Some("gone\tfishing".to_owned())
        );
    }

    #[test]
    fn takes_blank_or_absent_text_for_none() {
        assert_eq!(trimmed_non_empty(Some("")), None);
        assert_eq!(trimmed_non_empty(Some(" \t\n")), None);
        assert_eq!(trimmed_non_empty(None::<String>), None);
    }
}
