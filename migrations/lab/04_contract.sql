-- =====================================================================
-- FIXED migration, phase 3/3: CONTRACT. Run only after 03_backfill shows 0 NULLs.
-- Safe while app v1 is running BECAUSE the trigger stays: v1 never sets
-- rider_id, the trigger does. Dropping the trigger is a separate, later
-- step that is only allowed once no v1 instance is left (measured: dropping
-- it early makes every v1 insert fail with a NOT NULL violation).
-- =====================================================================
\set ON_ERROR_STOP 1
\timing on
SET lock_timeout = '3s';

-- validate old rows without blocking writes (SHARE UPDATE EXCLUSIVE)
ALTER TABLE trips VALIDATE CONSTRAINT trips_request_rider_fkey;

-- NOT NULL without a long exclusive scan: validated CHECK first (PG12+)
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_attribute
                   WHERE attrelid = 'trips'::regclass AND attname = 'rider_id' AND attnotnull) THEN
        IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'trips_rider_id_not_null') THEN
            ALTER TABLE trips ADD CONSTRAINT trips_rider_id_not_null
                CHECK (rider_id IS NOT NULL) NOT VALID;
        END IF;
    END IF;
END $$;
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'trips_rider_id_not_null') THEN
        ALTER TABLE trips VALIDATE CONSTRAINT trips_rider_id_not_null;
        ALTER TABLE trips ALTER COLUMN rider_id SET NOT NULL;
        ALTER TABLE trips DROP CONSTRAINT trips_rider_id_not_null;
    END IF;
END $$;

-- index for Q2, without blocking writes; refuse to keep a broken one
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
               WHERE c.relname = 'trips_rider_accepted_idx' AND NOT i.indisvalid) THEN
        RAISE EXCEPTION 'invalid index trips_rider_accepted_idx: DROP INDEX CONCURRENTLY it, then re-run';
    END IF;
END $$;
CREATE INDEX CONCURRENTLY IF NOT EXISTS trips_rider_accepted_idx
    ON trips (rider_id, accepted_at DESC);

ANALYZE trips;
