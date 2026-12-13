CREATE TABLE project_read_positions (
    block_id TEXT NOT NULL REFERENCES watchers(block_id),
    project INTEGER NOT NULL REFERENCES items(id),
    acknowledged INTEGER NOT NULL,
    PRIMARY KEY(block_id, project)
);
