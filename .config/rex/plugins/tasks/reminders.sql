CREATE TABLE reminders (
    id INTEGER PRIMARY KEY,
    project INTEGER NOT NULL REFERENCES items,
    due INTEGER NOT NULL,
    description TEXT NOT NULL,
    block_id TEXT NOT NULL,
    agent TEXT NOT NULL,
    pane_name TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'scheduled',
    event INTEGER UNIQUE REFERENCES events
);
CREATE INDEX reminders_due ON reminders(due) WHERE status='scheduled';
CREATE INDEX project_reminders ON reminders(project,id);
CREATE TABLE reminder_deliveries (
    event INTEGER NOT NULL REFERENCES events,
    block_id TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending',
    PRIMARY KEY(event,block_id)
);
CREATE INDEX recipient_reminders ON reminder_deliveries(block_id,event);
CREATE INDEX pending_reminders ON reminder_deliveries(event) WHERE status='pending';
