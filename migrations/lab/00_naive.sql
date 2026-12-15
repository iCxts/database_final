-- =====================================================================
-- Baseline: the "obvious" migration most people write first.
-- Part A fails on existing rows (like the NOT NULL demo in class).
-- Part B works, but in ONE transaction: ACCESS EXCLUSIVE on trips for
-- the whole run. Rolled back at the end so the lab DB stays unchanged.
-- =====================================================================
\timing on

-- A: one-liner. Existing 1M rows have no value -> error.
ALTER TABLE trips ADD COLUMN rider_id bigint NOT NULL REFERENCES riders (rider_id);

-- B: "fixed" one-transaction version
BEGIN;
ALTER TABLE trips ADD COLUMN rider_id bigint;
UPDATE trips t SET rider_id = rr.rider_id
  FROM ride_requests rr WHERE rr.request_id = t.request_id;
ALTER TABLE trips ALTER COLUMN rider_id SET NOT NULL;
ALTER TABLE trips ADD FOREIGN KEY (rider_id) REFERENCES riders (rider_id);
CREATE INDEX ON trips (rider_id, accepted_at DESC);
SELECT pg_sleep(0);   -- end of work; lock held until here
ROLLBACK;
