-- Snapshot names with each contribution and claim. Older names cannot be reconstructed.
ALTER TABLE events ADD COLUMN pane_name TEXT NOT NULL DEFAULT '';
ALTER TABLE items ADD COLUMN pane_name TEXT NOT NULL DEFAULT '';
ALTER TABLE items ADD COLUMN owner_pane_name TEXT NOT NULL DEFAULT '';
ALTER TABLE coordinators ADD COLUMN pane_name TEXT NOT NULL DEFAULT '';
ALTER TABLE artifacts ADD COLUMN pane_name TEXT NOT NULL DEFAULT '';
