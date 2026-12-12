ALTER TABLE items ADD COLUMN priority INTEGER NOT NULL DEFAULT 0
    CHECK (typeof(priority)='integer' AND priority BETWEEN -2147483648 AND 2147483647);

-- Each queue can stop at its first free task, even across several lanes.
CREATE INDEX ready_all ON items(priority DESC, id)
    WHERE kind='task' AND deleted=0 AND effective_status='todo';
CREATE INDEX ready_project ON items(project, priority DESC, id)
    WHERE kind='task' AND deleted=0 AND effective_status='todo';
CREATE INDEX ready_lane ON items(lane, priority DESC, id)
    WHERE kind='task' AND deleted=0 AND effective_status='todo';
CREATE INDEX task_priority_events ON events(item, id)
    WHERE kind='task' AND action IN ('created','prioritized');

CREATE TABLE task_scopes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    task INTEGER NOT NULL REFERENCES items,
    repo TEXT NOT NULL,
    path TEXT NOT NULL,
    UNIQUE (task, repo, path)
);
CREATE INDEX scopes_by_task ON task_scopes(task, id);
CREATE INDEX scopes_by_repo ON task_scopes(repo, path, task);

-- A reopened dependency must not silently release an active agent's files.
CREATE VIEW reserving_tasks AS
    SELECT * FROM items WHERE kind='task' AND deleted=0 AND
        (status IN ('in progress','in review','integrating') OR
         (status='blocked' AND owner_block<>''));
CREATE VIEW held_task_scopes AS
    SELECT s.id,s.task,i.project,i.lane,i.title,s.repo,s.path,i.status,
        coalesce(nullif(i.owner_block,''),i.block_id) AS owner_block,
        coalesce(nullif(i.owner_agent,''),i.agent) AS owner_agent
    FROM task_scopes s JOIN reserving_tasks i ON i.id=s.task;

-- Match literal path components. Underscores, percent signs, brackets and
-- other legal filename characters have no wildcard semantics.
CREATE VIEW task_scope_conflicts AS
    SELECT w.task AS requester,h.*
    FROM task_scopes w JOIN held_task_scopes h ON w.repo=h.repo AND w.task<>h.task
    WHERE w.path=h.path OR w.path='.' OR h.path='.' OR
        instr(w.path,h.path||'/')=1 OR instr(h.path,w.path||'/')=1;

-- Manual status changes and reopens use the same admission rule as claim.
CREATE TRIGGER reserve_task_scopes AFTER UPDATE OF status,owner_block,deleted ON items
WHEN EXISTS (SELECT 1 FROM reserving_tasks WHERE id=NEW.id)
    AND EXISTS (SELECT 1 FROM task_scope_conflicts WHERE requester=NEW.id)
BEGIN
    SELECT RAISE(ABORT,'File scope conflict. Read conflicts for the task to contact its blocker');
END;
