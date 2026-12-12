CREATE TABLE watchers (
    block_id TEXT PRIMARY KEY,
    acknowledged INTEGER NOT NULL DEFAULT 0,
    revision INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE watches (
    id INTEGER PRIMARY KEY,
    block_id TEXT NOT NULL REFERENCES watchers(block_id),
    item INTEGER NOT NULL REFERENCES items,
    starts_after INTEGER NOT NULL,
    UNIQUE(block_id, item)
);
CREATE TABLE coordinators (
    project INTEGER PRIMARY KEY REFERENCES items,
    block_id TEXT NOT NULL,
    agent TEXT NOT NULL
);
CREATE TABLE artifacts (
    id INTEGER PRIMARY KEY,
    item INTEGER NOT NULL REFERENCES items,
    location TEXT NOT NULL,
    kind TEXT NOT NULL,
    title TEXT NOT NULL,
    description TEXT NOT NULL,
    agent TEXT NOT NULL,
    block_id TEXT NOT NULL,
    removed INTEGER NOT NULL DEFAULT 0,
    UNIQUE(item, location)
);
CREATE INDEX item_artifacts ON artifacts(item, removed, id);
