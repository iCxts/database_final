-- =====================================================================
-- FIXED migration, phase 1/3: EXPAND. Safe while app v1 is running.
-- Changes vs the AI draft:
--   * idempotent: every step can be re-run after a partial failure
--   * composite FK (request_id, rider_id) -> ride_requests: the copy
--     can never disagree with its request (AI draft only had FK -> riders)
-- Run in psql autocommit mode (CONCURRENTLY cannot run in a transaction).
-- =====================================================================
\set ON_ERROR_STOP 1
\timing on
SET lock_timeout = '3s';

-- 1. column + trigger in one transaction: no row can be inserted without a value
BEGIN;
ALTER TABLE trips ADD COLUMN IF NOT EXISTS rider_id bigint;

CREATE OR REPLACE FUNCTION trips_set_rider_id() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    SELECT rr.rider_id INTO NEW.rider_id
    FROM ride_requests rr
    WHERE rr.request_id = NEW.request_id;
    RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS trips_set_rider_id ON trips;
CREATE TRIGGER trips_set_rider_id
    BEFORE INSERT OR UPDATE OF request_id ON trips
    FOR EACH ROW EXECUTE FUNCTION trips_set_rider_id();
COMMIT;

-- 2. target for the composite FK: UNIQUE (request_id, rider_id) on ride_requests.
--    Built CONCURRENTLY (no write block), then attached as a constraint.
--    IF NOT EXISTS would silently keep an INVALID index from an earlier failed
--    run, so drop an invalid one first.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
               WHERE c.relname = 'ride_requests_request_rider_uq' AND NOT i.indisvalid) THEN
        RAISE EXCEPTION 'invalid index ride_requests_request_rider_uq left by a failed run: '
                        'DROP INDEX CONCURRENTLY ride_requests_request_rider_uq; then re-run';
    END IF;
END $$;
CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS ride_requests_request_rider_uq
    ON ride_requests (request_id, rider_id);

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'ride_requests_request_rider_uq') THEN
        ALTER TABLE ride_requests
            ADD CONSTRAINT ride_requests_request_rider_uq
            UNIQUE USING INDEX ride_requests_request_rider_uq;
    END IF;
END $$;

-- 3. composite FK, NOT VALID: checks new/changed rows now, old rows later.
--    MATCH SIMPLE: rows with rider_id still NULL are skipped until backfilled.
--    Implies rider_id -> riders through ride_requests, so no separate FK needed.
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'trips_request_rider_fkey') THEN
        ALTER TABLE trips
            ADD CONSTRAINT trips_request_rider_fkey
            FOREIGN KEY (request_id, rider_id)
            REFERENCES ride_requests (request_id, rider_id) NOT VALID;
    END IF;
END $$;
