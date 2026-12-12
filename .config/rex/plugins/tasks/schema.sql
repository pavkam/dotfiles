CREATE TABLE items (
    id INTEGER PRIMARY KEY,
    kind TEXT NOT NULL,
    parent INTEGER REFERENCES items,
    project INTEGER REFERENCES items,
    lane INTEGER REFERENCES items,
    title TEXT NOT NULL DEFAULT '',
    description TEXT NOT NULL DEFAULT '',
    color TEXT NOT NULL DEFAULT '',
    icon TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL DEFAULT '',
    superseded_by INTEGER REFERENCES items,
    owner_block TEXT NOT NULL DEFAULT '',
    owner_agent TEXT NOT NULL DEFAULT '',
    effective_status TEXT NOT NULL DEFAULT '',
    satisfied INTEGER NOT NULL DEFAULT 0,
    completed INTEGER NOT NULL DEFAULT 0,
    total INTEGER NOT NULL DEFAULT 0,
    deleted INTEGER NOT NULL DEFAULT 0,
    version INTEGER NOT NULL DEFAULT 0,
    block_id TEXT NOT NULL,
    agent TEXT NOT NULL
);
CREATE INDEX by_parent ON items(parent, kind, deleted, id);
CREATE INDEX by_project ON items(project, kind, deleted, id);
CREATE INDEX by_kind ON items(kind, deleted, id);
CREATE INDEX by_lane ON items(lane, kind, deleted, effective_status, id);
CREATE INDEX by_successor ON items(superseded_by);
CREATE TABLE dependencies (
    dependent INTEGER NOT NULL REFERENCES items,
    prerequisite INTEGER NOT NULL REFERENCES items,
    PRIMARY KEY (dependent, prerequisite)
);
CREATE INDEX dependents ON dependencies(prerequisite, dependent);

-- Arrows point from an item to an input used to compute its state.
CREATE VIEW inputs AS
    SELECT parent AS dependent, id AS prerequisite, 'child' AS relation
    FROM items WHERE kind IN ('task','lane') AND deleted=0
    UNION ALL
    SELECT d.dependent, d.prerequisite, 'requires' FROM dependencies d
    JOIN items p ON p.id=d.prerequisite AND p.deleted=0
    JOIN items i ON i.id=d.dependent AND i.deleted=0
    UNION ALL
    SELECT t.id, d.prerequisite, 'project requires' FROM dependencies d
    JOIN items t ON t.project=d.dependent AND t.kind='task' AND t.deleted=0
    JOIN items p ON p.id=d.prerequisite AND p.deleted=0
    UNION ALL
    SELECT t.id, p.id, 'replacement' FROM items t
    JOIN items p ON p.id=t.superseded_by AND p.deleted=0 WHERE t.deleted=0;

CREATE TABLE events (
    id INTEGER PRIMARY KEY,
    item INTEGER NOT NULL REFERENCES items,
    project INTEGER,
    lane INTEGER,
    parent INTEGER,
    kind TEXT NOT NULL,
    action TEXT NOT NULL,
    at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    block_id TEXT NOT NULL,
    agent TEXT NOT NULL,
    changes TEXT NOT NULL
);
CREATE INDEX item_history ON events(item, id);
CREATE INDEX project_history ON events(project, id);
CREATE INDEX lane_history ON events(lane, id);
CREATE INDEX parent_history ON events(parent, id);
PRAGMA user_version=1;
