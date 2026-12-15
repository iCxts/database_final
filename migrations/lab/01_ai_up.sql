-- =====================================================================
-- AI DRAFT, verbatim (fresh Claude agent, no project context, 15 Dec 2026).
-- Prompt: "Write a Postgres migration for this, for a table that already
-- has 1 million rows." Change: trips.rider_id NOT NULL + FK + index.
-- Only change: psql \timing and ON_ERROR_STOP for the lab.
-- Run in psql autocommit mode (steps 3 and 5 cannot run in a transaction).
-- =====================================================================
\set ON_ERROR_STOP 1
\timing on

SET lock_timeout = '3s';

-- Step 1 (one transaction): nullable column + trigger that fills new/changed rows
BEGIN;

ALTER TABLE trips ADD COLUMN rider_id bigint;

CREATE FUNCTION trips_set_rider_id() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    SELECT rr.rider_id INTO NEW.rider_id
    FROM ride_requests rr
    WHERE rr.request_id = NEW.request_id;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trips_set_rider_id
BEFORE INSERT OR UPDATE OF request_id ON trips
FOR EACH ROW EXECUTE FUNCTION trips_set_rider_id();

COMMIT;

-- Step 2: FK as NOT VALID (short lock; new writes are checked)
ALTER TABLE trips
    ADD CONSTRAINT trips_rider_id_fkey
    FOREIGN KEY (rider_id) REFERENCES riders (rider_id) NOT VALID;

-- Step 3 (no transaction): batched backfill, commit per batch
DO $$
DECLARE
    batch_size constant int := 10000;
    max_id bigint;
    cur    bigint := 0;
BEGIN
    SELECT coalesce(max(trip_id), 0) INTO max_id FROM trips;
    WHILE cur < max_id LOOP
        UPDATE trips t
           SET rider_id = rr.rider_id
          FROM ride_requests rr
         WHERE rr.request_id = t.request_id
           AND t.trip_id >  cur
           AND t.trip_id <= cur + batch_size
           AND t.rider_id IS NULL;
        cur := cur + batch_size;
        COMMIT;
        PERFORM pg_sleep(0.05);
    END LOOP;
END $$;

SELECT count(*) AS null_rider_ids FROM trips WHERE rider_id IS NULL;

-- Step 4: validate FK; NOT NULL via validated CHECK (PG12+ skips the scan)
ALTER TABLE trips VALIDATE CONSTRAINT trips_rider_id_fkey;

ALTER TABLE trips
    ADD CONSTRAINT trips_rider_id_not_null CHECK (rider_id IS NOT NULL) NOT VALID;
ALTER TABLE trips VALIDATE CONSTRAINT trips_rider_id_not_null;
ALTER TABLE trips ALTER COLUMN rider_id SET NOT NULL;
ALTER TABLE trips DROP CONSTRAINT trips_rider_id_not_null;

-- Step 5 (no transaction): index without blocking writes
CREATE INDEX CONCURRENTLY trips_rider_id_accepted_at_idx
    ON trips (rider_id, accepted_at DESC);

VACUUM (ANALYZE) trips;
