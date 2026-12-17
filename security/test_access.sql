-- =====================================================================
-- Tests for security/access.sql. Every check runs under SET ROLE, never
-- as the owner (the owner/superuser bypasses RLS, so an owner test would
-- pass for the wrong reason). Each "denied" check has a positive control
-- next to it, so a 0 means "hidden", not "query broken".
-- Writes happen inside BEGIN ... ROLLBACK: the data is not changed.
--   psql -X -d rideloop -f security/test_access.sql | tee out/access_tests.txt
-- =====================================================================
\set ON_ERROR_STOP 1
\pset footer off
\pset tuples_only on
\pset format unaligned

-- Helpers (dropped at the end). SECURITY INVOKER: they run as the
-- current (restricted) role.
DROP SCHEMA IF EXISTS rl_test CASCADE;
CREATE SCHEMA rl_test;
CREATE FUNCTION rl_test.expect_count(label text, q text, expected bigint) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
    EXECUTE q INTO n;
    RETURN format('%s  %s  (got %s, expected %s)',
                  CASE WHEN n = expected THEN 'PASS' ELSE 'FAIL' END, label, n, expected);
EXCEPTION WHEN others THEN
    RETURN format('FAIL  %s  (error %s: %s)', label, SQLSTATE, SQLERRM);
END $$;
CREATE FUNCTION rl_test.expect_error(label text, q text, state text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE q;
    RETURN format('FAIL  %s  (no error, expected %s)', label, state);
EXCEPTION WHEN others THEN
    RETURN format('%s  %s  (%s: %s)',
                  CASE WHEN SQLSTATE = state THEN 'PASS' ELSE 'FAIL' END, label, SQLSTATE, SQLERRM);
END $$;
GRANT USAGE ON SCHEMA rl_test TO PUBLIC;

-- ---------------------------------------------------------------------
-- Test subjects and the TRUE numbers, read as owner (sees everything)
-- ---------------------------------------------------------------------
SELECT r.rider_id AS rider,
       (SELECT count(*) FROM ride_requests WHERE rider_id = r.rider_id) AS rider_requests,
       (SELECT count(*) FROM trips t JOIN ride_requests q USING (request_id)
         WHERE q.rider_id = r.rider_id) AS rider_trips,
       (SELECT count(DISTINCT t.driver_id) FROM trips t JOIN ride_requests q USING (request_id)
         WHERE q.rider_id = r.rider_id) AS rider_drivers,
       (SELECT min(request_id) FROM ride_requests WHERE rider_id <> r.rider_id AND status = 'open')
         AS other_open_request
FROM riders r WHERE r.rider_id = 1698 \gset

SELECT d.driver_id AS driver, d.city_id AS driver_city,
       (SELECT count(*) FROM trips WHERE driver_id = d.driver_id) AS driver_trips,
       (SELECT count(DISTINCT q.rider_id) FROM trips t JOIN ride_requests q USING (request_id)
         WHERE t.driver_id = d.driver_id) AS driver_riders,
       (SELECT count(*) FROM ride_requests WHERE status = 'open' AND city_id = d.city_id)
         AS city_open
FROM drivers d
WHERE d.status = 'active'
  AND EXISTS (SELECT 1 FROM ride_requests q JOIN vehicles v ON v.vehicle_type = q.vehicle_type
              WHERE q.status = 'open' AND q.city_id = d.city_id
                AND v.driver_id = d.driver_id AND v.is_active)
ORDER BY d.driver_id LIMIT 1 \gset

SELECT q.request_id AS open_req, v.vehicle_id AS veh
FROM ride_requests q JOIN vehicles v ON v.vehicle_type = q.vehicle_type
WHERE q.status = 'open' AND q.city_id = :driver_city AND v.driver_id = :driver AND v.is_active
ORDER BY q.request_id LIMIT 1 \gset

SELECT (SELECT driver_id FROM drivers WHERE driver_id <> :driver ORDER BY driver_id LIMIT 1) AS other_driver,
       (SELECT count(*) FROM trips) AS all_trips,
       (SELECT count(*) FROM riders) AS all_riders,
       (SELECT count(*) FROM trips t JOIN ride_requests q USING (request_id) WHERE q.city_id = 1)
         AS bcn_trips,
       (SELECT count(*) FROM drivers WHERE city_id = 1) AS bcn_drivers,
       (SELECT min(driver_id) FROM drivers WHERE city_id = 1) AS bcn_driver,
       (SELECT min(driver_id) FROM drivers WHERE city_id = 2) AS sg_driver,
       (SELECT sum(fare_local) FROM trips WHERE status = 'completed') AS all_fares \gset

\echo 'Subjects: rider' :rider '(' :rider_requests 'requests,' :rider_trips 'trips) | driver' :driver 'city' :driver_city '(' :driver_trips 'trips) | open request' :open_req 'vehicle' :veh

-- =====================================================================
\echo ''
\echo '== 1. Rider app (rideloop.rider_id =' :rider ')'
SET ROLE rideloop_rider_app;
SELECT rl_test.expect_count('no rider id set -> sees 0 trips (default deny)',
       'SELECT count(*) FROM trips', 0);
SELECT set_config('rideloop.rider_id', :'rider', false) IS NOT NULL AS id_set \g /dev/null
SELECT rl_test.expect_count('sees all own requests (positive control)',
       'SELECT count(*) FROM ride_requests', :rider_requests);
SELECT rl_test.expect_count('sees all own trips, and only those',
       'SELECT count(*) FROM trips', :rider_trips);
SELECT rl_test.expect_count('sees 1 rider row (self)',
       'SELECT count(*) FROM riders', 1);
SELECT rl_test.expect_count('sees only the drivers of own trips (name only)',
       'SELECT count(full_name) FROM drivers', :rider_drivers);
SELECT rl_test.expect_error('driver phone is hidden (column grant)',
       'SELECT phone FROM drivers', '42501');
SELECT rl_test.expect_error('SELECT * on drivers fails too (allow-list)',
       'SELECT * FROM drivers', '42501');
SELECT rl_test.expect_count('no live position: no active trip right now',
       'SELECT count(*) FROM driver_last_location', 0);
SELECT rl_test.expect_error('cannot DELETE trips',
       'DELETE FROM trips', '42501');
SELECT rl_test.expect_count('cancel another rider''s open request -> 0 rows touched',
       format('WITH u AS (UPDATE ride_requests SET status = ''cancelled'', closed_at = now()
               WHERE request_id = %s RETURNING 1) SELECT count(*) FROM u', :'other_open_request'), 0);
SELECT rl_test.expect_error('cannot book a ride in another rider''s name',
       format('INSERT INTO ride_requests (rider_id, city_id, pickup_district_id, pickup_lat, pickup_lng,
               dropoff_lat, dropoff_lng, vehicle_type)
               SELECT %s, city_id, pickup_district_id, pickup_lat, pickup_lng, dropoff_lat,
                      dropoff_lng, vehicle_type FROM ride_requests LIMIT 1', :rider + 1), '42501');
RESET ROLE;

-- =====================================================================
\echo ''
\echo '== 2. Driver app (rideloop.driver_id =' :driver ')'
SET ROLE rideloop_driver_app;
SELECT set_config('rideloop.driver_id', :'driver', false) IS NOT NULL AS id_set \g /dev/null
SELECT rl_test.expect_count('sees own trips only',
       'SELECT count(*) FROM trips', :driver_trips);
SELECT rl_test.expect_count('sees 1 driver row (self, all columns)',
       'SELECT count(phone) FROM drivers', 1);
SELECT rl_test.expect_count('job board: open requests in own city',
       'SELECT count(*) FROM ride_requests WHERE status = ''open''', :city_open);
SELECT rl_test.expect_count('sees names of own riders only',
       'SELECT count(full_name) FROM riders', :driver_riders);
SELECT rl_test.expect_error('rider phone is hidden',
       'SELECT phone FROM riders', '42501');
SELECT rl_test.expect_error('cannot INSERT a trip directly (must use accept_ride)',
       'INSERT INTO trips (request_id, driver_id, vehicle_id, vehicle_type) VALUES (1, 1, 1, ''car'')',
       '42501');
SELECT rl_test.expect_error('cannot set request status directly',
       'UPDATE ride_requests SET status = ''accepted''', '42501');
SELECT rl_test.expect_error('cannot move another driver''s pin (RLS WITH CHECK)',
       format('INSERT INTO driver_last_location VALUES (%s, point(2.17, 41.39), true, true, now())
               ON CONFLICT (driver_id) DO UPDATE SET pos = EXCLUDED.pos', :other_driver), '42501');
BEGIN;
SELECT rl_test.expect_count('own location ping works (positive control)',
       format('WITH u AS (INSERT INTO driver_last_location VALUES (%s, point(2.17, 41.39), true, true, now())
               ON CONFLICT (driver_id) DO UPDATE SET pos = EXCLUDED.pos, updated_at = EXCLUDED.updated_at
               RETURNING 1) SELECT count(*) FROM u', :driver), 1);
SELECT rl_test.expect_count('accept_ride() on an open request -> 1 trip',
       format('SELECT count(accept_ride(%s, %s))', :open_req, :veh), 1);
SELECT rl_test.expect_count('accept the same request again -> NULL (already taken)',
       format('SELECT count(accept_ride(%s, %s))', :open_req, :veh), 0);
SELECT rl_test.expect_count('the new trip is visible to this driver',
       'SELECT count(*) FROM trips', :driver_trips + 1);
ROLLBACK;
SELECT set_config('rideloop.driver_id', '', false) \g /dev/null
BEGIN;
SELECT rl_test.expect_count('driver id cleared -> accept_ride accepts nothing',
       format('SELECT count(accept_ride(%s, %s))', :open_req, :veh), 0);
ROLLBACK;
RESET ROLE;
\echo '   (owner check: the open request is still open after ROLLBACK)'
SELECT format('%s  request %s status after test = %s',
              CASE WHEN status = 'open' THEN 'PASS' ELSE 'FAIL' END, request_id, status)
FROM ride_requests WHERE request_id = :open_req;

-- =====================================================================
\echo ''
\echo '== 3. City ops, Barcelona (rideloop_ops_bcn)'
SET ROLE rideloop_ops_bcn;
SELECT rl_test.expect_count('sees all Barcelona trips',
       'SELECT count(*) FROM trips', :bcn_trips);
SELECT rl_test.expect_count('sees 0 Singapore requests',
       'SELECT count(*) FROM ride_requests WHERE city_id = 2', 0);
SELECT rl_test.expect_count('sees Barcelona drivers WITH phone numbers',
       'SELECT count(phone) FROM drivers', :bcn_drivers);
BEGIN;
SELECT rl_test.expect_count('can suspend a Barcelona driver',
       format('WITH u AS (UPDATE drivers SET status = ''suspended'' WHERE driver_id = %s RETURNING 1)
               SELECT count(*) FROM u', :bcn_driver), 1);
SELECT rl_test.expect_count('cannot suspend a Singapore driver (0 rows)',
       format('WITH u AS (UPDATE drivers SET status = ''suspended'' WHERE driver_id = %s RETURNING 1)
               SELECT count(*) FROM u', :sg_driver), 0);
SELECT rl_test.expect_error('cannot move a driver to Singapore (WITH CHECK; no grant on city_id)',
       format('UPDATE drivers SET city_id = 2 WHERE driver_id = %s', :bcn_driver), '42501');
SELECT rl_test.expect_error('cannot change a driver''s name',
       format('UPDATE drivers SET full_name = ''X'' WHERE driver_id = %s', :bcn_driver), '42501');
ROLLBACK;
RESET ROLE;

-- =====================================================================
\echo ''
\echo '== 4. Analyst (all rows, no personal data)'
SET ROLE rideloop_analyst;
SET default_transaction_read_only = on;   -- what a LOGIN member gets from ALTER ROLE ... SET
SELECT rl_test.expect_count('sees ALL trips, both cities',
       'SELECT count(*) FROM trips', :all_trips);
SELECT rl_test.expect_count('revenue total matches the owner''s (positive control)',
       format('SELECT CASE WHEN sum(fare_local) = %s THEN 1 ELSE 0 END FROM trips WHERE status = ''completed''',
              :'all_fares'), 1);
SELECT rl_test.expect_count('counts riders without seeing who they are',
       'SELECT count(rider_id) FROM riders', :all_riders);
SELECT rl_test.expect_error('rider email hidden',      'SELECT email FROM riders', '42501');
SELECT rl_test.expect_error('SELECT * on riders fails', 'SELECT * FROM riders', '42501');
SELECT rl_test.expect_error('exact pickup GPS hidden', 'SELECT pickup_lat FROM ride_requests', '42501');
SELECT rl_test.expect_error('routes hidden',            'SELECT route FROM trips', '42501');
SELECT rl_test.expect_error('rating comments hidden',   'SELECT comment FROM trip_ratings', '42501');
SELECT rl_test.expect_error('no live positions',        'SELECT count(*) FROM driver_last_location', '42501');
SELECT rl_test.expect_error('DELETE stopped by the read-only DEFAULT',
       'DELETE FROM trip_ratings', '25006');
RESET default_transaction_read_only;      -- any session can do this: a default is not a wall
SELECT rl_test.expect_error('... read-only switched off: DELETE still denied (no grant = the wall)',
       'DELETE FROM trip_ratings', '42501');
SELECT rl_test.expect_error('... and no CREATE in public (PG14 default closed)',
       'CREATE TABLE public.analyst_scratch (x int)', '42501');
RESET ROLE;

-- =====================================================================
\echo ''
\echo '== 5. accept_ride is locked down'
SET ROLE rideloop_rider_app;
SELECT rl_test.expect_error('rider app cannot call accept_ride',
       format('SELECT accept_ride(%s, %s)', :open_req, :veh), '42501');
RESET ROLE;
SELECT format('%s  accept_ride is SECURITY DEFINER with a fixed search_path',
              CASE WHEN prosecdef AND proconfig::text LIKE '%search_path=public, pg_temp%'
                   THEN 'PASS' ELSE 'FAIL' END)
FROM pg_proc WHERE proname = 'accept_ride';

DROP SCHEMA rl_test CASCADE;
