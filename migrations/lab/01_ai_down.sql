-- AI DRAFT down migration, verbatim (see 01_ai_up.sql).
\set ON_ERROR_STOP 1
\timing on
SET lock_timeout = '3s';

DROP INDEX CONCURRENTLY IF EXISTS trips_rider_id_accepted_at_idx;

BEGIN;
DROP TRIGGER  IF EXISTS trips_set_rider_id ON trips;
DROP FUNCTION IF EXISTS trips_set_rider_id();
ALTER TABLE trips DROP COLUMN IF EXISTS rider_id;
COMMIT;
