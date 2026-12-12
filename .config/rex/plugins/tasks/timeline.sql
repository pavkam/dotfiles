CREATE INDEX timeline_by_actor ON events(block_id, id) WHERE action<>'state';
CREATE INDEX timeline_titles ON events(item, id) WHERE action IN ('created','updated')
    AND json_type(changes,'$.title')='array';
CREATE INDEX timeline_owners ON events(item, id) WHERE json_type(changes,'$.owner_block')='array';
