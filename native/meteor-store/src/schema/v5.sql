-- What arrives while the user's own member event is unknown never notifies.
-- Rooms stored so far have been counting, and go on doing so.
ALTER TABLE rooms ADD COLUMN notifies_after TEXT;
ALTER TABLE rooms ADD COLUMN own_member_known INTEGER NOT NULL DEFAULT 1;
