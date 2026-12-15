-- SUPERSEDED by accept_ride.sql. Kept only so race_test.sh Part 5a can show its bug:
-- driver/vehicle rows are read through the join but NOT locked, so a driver
-- suspended at the same moment can still get the trip (AI log entry 9).
-- =====================================================================
-- D4 critical write: a driver accepts a ride request.
-- Rule: one request is accepted by EXACTLY ONE driver, even if several
-- press "Accept" at the same instant.
--
-- One statement, READ COMMITTED (the default):
--   1. UPDATE ... WHERE status = 'open' takes the row lock on the request.
--      Concurrent callers wait on that lock. When the winner commits, Postgres
--      re-checks their WHERE against the new row version (status is now
--      'accepted'), so they update 0 rows.
--   2. The INSERT reads only from the UPDATE's RETURNING, so a caller that
--      updated 0 rows inserts 0 rows: a clean "already taken", not an error.
--   Backstops in the schema: UNIQUE (trips.request_id) and the partial unique
--   index "one active trip per driver".
-- The same WHERE also closes the D2 known gaps: driver active, same city,
-- vehicle active and of the requested type.
--
-- psql usage:  psql -v request_id=1 -v driver_id=7 -v vehicle_id=7 -f critical/accept_ride.sql
-- App result:  1 row  -> you got the ride
--              0 rows -> already taken / no longer open / driver not eligible
--              SQLSTATE 23505 on trips_one_active_per_driver -> driver already busy
-- =====================================================================
WITH claim AS (
    UPDATE ride_requests r
       SET status = 'accepted'
      FROM drivers d
      JOIN vehicles v ON v.driver_id = d.driver_id
     WHERE r.request_id   = :request_id
       AND r.status       = 'open'
       AND d.driver_id    = :driver_id
       AND d.status       = 'active'
       AND d.city_id      = r.city_id
       AND v.vehicle_id   = :vehicle_id
       AND v.is_active
       AND v.vehicle_type = r.vehicle_type
    RETURNING r.request_id, r.vehicle_type
)
INSERT INTO trips (request_id, driver_id, vehicle_id, vehicle_type)
SELECT request_id, :driver_id, :vehicle_id, vehicle_type
FROM claim
RETURNING trip_id, request_id, driver_id, accepted_at;
