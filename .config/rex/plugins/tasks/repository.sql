-- Keep pre-split event cursors and item IDs meaningful in every migrated repository.
CREATE TABLE legacy_cursors (item_floor INTEGER NOT NULL, event_floor INTEGER NOT NULL);
INSERT INTO legacy_cursors VALUES(0,0);
CREATE VIEW board_revision AS
SELECT max(event_floor,(SELECT coalesce(max(id),0) FROM events)) AS revision FROM legacy_cursors;
