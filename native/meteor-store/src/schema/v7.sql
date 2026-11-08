-- Finds the gap a page of history fetched from a token goes behind, without
-- reading every chunk of the room.
CREATE INDEX chunks_gap ON chunks(room_id, gap_token) WHERE gap_token IS NOT NULL;
