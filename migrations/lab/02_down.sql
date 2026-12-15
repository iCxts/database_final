-- =====================================================================
-- FIXED migration: the way back. Idempotent, reverse order.
-- Deploy the app version that no longer READS trips.rider_id first.
-- No data is lost: rider_id is a copy of ride_requests.rider_id.
-- =====================================================================
\set ON_ERROR_STOP 1
\timing on
SET lock_timeout = '3s';

DROP INDEX CONCURRENTLY IF EXISTS trips_rider_accepted_idx;

BEGIN;
ALTER TABLE trips DROP CONSTRAINT IF EXISTS trips_request_rider_fkey;
DROP TRIGGER  IF EXISTS trips_set_rider_id ON trips;
DROP FUNCTION IF EXISTS trips_set_rider_id();
ALTER TABLE trips DROP COLUMN IF EXISTS rider_id;
ALTER TABLE ride_requests DROP CONSTRAINT IF EXISTS ride_requests_request_rider_uq;  -- drops its index
DROP INDEX IF EXISTS ride_requests_request_rider_uq;  -- if it was never attached
COMMIT;
