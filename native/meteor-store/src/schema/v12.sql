-- What the homeserver said about a web page a message links to, by its URL,
-- with when it said so. `open_graph` is the answer's JSON, and NULL where the
-- server could not preview the page.
CREATE TABLE link_previews(
    url TEXT PRIMARY KEY NOT NULL,
    fetched_at INTEGER NOT NULL,
    open_graph TEXT
) STRICT, WITHOUT ROWID;
CREATE INDEX link_previews_by_age ON link_previews(fetched_at);
