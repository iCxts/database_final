-- =====================================================================
-- D4 critical write: a driver accepts a ride request.
-- Rule: one request is accepted by EXACTLY ONE driver, even if several
-- press "Accept" at the same instant.
--
-- One statement, READ COMMITTED (the default):
--   1. eligible: the driver must be active and the vehicle active. FOR SHARE
--      locks both rows, so a concurrent suspension waits for us, or, if it
--      committed first, Postgres re-checks the row and we find no eligible
--      driver. (v1 read these rows without a lock: AI log entry 9.)
--   2. claim: UPDATE ... WHERE status = 'open' takes the row lock on the
--      request. Concurrent drivers wait on it. When the winner commits,
--      Postgres re-checks their WHERE against the new row (status is now
--      'accepted'), so they update 0 rows.
--   3. The INSERT reads only from claim's RETURNING, so a loser inserts
--      0 rows: a clean "already taken", not an error.
--   Backstops in the schema: UNIQUE (trips.request_id) and the partial
--   unique index "one active trip per driver".
--
-- psql usage:  psql -v request_id=1 -v driver_id=7 -v vehicle_id=7 -f critical/accept_ride.sql
-- App result:  1 row  -> you got the ride
--              0 rows -> already taken / no longer open / driver or vehicle not eligible
--              SQLSTATE 23505 on trips_one_active_per_driver -> driver already busy
--                (e.g. the same driver tapped two requests at once); nothing is changed
-- =====================================================================
WITH eligible AS (
    SELECT d.driver_id, d.city_id, v.vehicle_id, v.vehicle_type
    FROM drivers d
    JOIN vehicles v ON v.driver_id = d.driver_id
    WHERE d.driver_id  = :driver_id
      AND d.status     = 'active'
      AND v.vehicle_id = :vehicle_id
      AND v.is_active
    FOR SHARE OF d, v
),
claim AS (
    UPDATE ride_requests r
       SET status = 'accepted'
      FROM eligible e
     WHERE r.request_id   = :request_id
       AND r.status       = 'open'
       AND r.city_id      = e.city_id
       AND r.vehicle_type = e.vehicle_type
    RETURNING r.request_id, r.vehicle_type
)
INSERT INTO trips (request_id, driver_id, vehicle_id, vehicle_type)
SELECT request_id, :driver_id, :vehicle_id, vehicle_type
FROM claim
RETURNING trip_id, request_id, driver_id, accepted_at;
