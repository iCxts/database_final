-- =====================================================================
-- D2 check: every business rule in schema.sql rejects bad data.
-- Run on a database that has ONLY schema.sql loaded:
--   psql -d rideloop_test -f schema/constraint_tests.sql
-- Each test runs inside a savepoint; it prints PASS when the bad write is
-- rejected (or the good write accepted), FAIL otherwise. Nothing is kept.
-- =====================================================================
\set ON_ERROR_STOP 1
\pset footer off
BEGIN;

CREATE TEMP TABLE results (n serial, test text, outcome text);

-- expect_fail(test name, SQL that must raise an error)
CREATE FUNCTION pg_temp.expect_fail(t text, q text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE c text; m text;
BEGIN
    BEGIN
        EXECUTE q;
        INSERT INTO results(test, outcome) VALUES (t, 'FAIL (write was accepted)');
    EXCEPTION WHEN others THEN
        -- print the constraint that fired, so a test passing for the wrong reason is visible
        GET STACKED DIAGNOSTICS c = CONSTRAINT_NAME, m = MESSAGE_TEXT;
        INSERT INTO results(test, outcome)
        VALUES (t, 'PASS  [' || SQLSTATE || '] '
                   || coalesce(nullif(c, ''), 'raised: ' || left(m, 60)));
    END;
END $$;

-- expect_ok(test name, SQL that must succeed)
CREATE FUNCTION pg_temp.expect_ok(t text, q text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE q;
    INSERT INTO results(test, outcome) VALUES (t, 'PASS');
EXCEPTION WHEN others THEN
    INSERT INTO results(test, outcome) VALUES (t, 'FAIL [' || SQLSTATE || '] ' || left(SQLERRM, 70));
END $$;

-- ---- fixtures (good data) ------------------------------------------
INSERT INTO districts (city_id, name, center_lat, center_lng) VALUES
    (1, 'Eixample', 41.3888, 2.1590),   -- district 1, Barcelona
    (2, 'Orchard',   1.3048, 103.8318);  -- district 2, Singapore
INSERT INTO riders (full_name, email, phone, home_city_id) VALUES
    ('Ana Puig', 'ana@example.com', '+34600000001', 1);
INSERT INTO drivers (full_name, email, phone, license_no, city_id, status) VALUES
    ('Jordi Vidal', 'jordi@example.com', '+34600000002', 'B-1001', 1, 'active'),
    ('Marc Soler',  'marc@example.com',  '+34600000003', 'B-1002', 1, 'active');
INSERT INTO vehicles (driver_id, vehicle_type, plate, model, seats) VALUES
    (1, 'car',     '1234-ABC', 'Toyota Corolla', 4),   -- vehicle 1
    (2, 'car',     '5678-DEF', 'Seat Leon',      4),   -- vehicle 2
    (1, 'scooter', 'S-0001',   'Vespa',          1),   -- vehicle 3
    (2, 'scooter', 'S-0002',   'Yamaha NMAX',    1);   -- vehicle 4
INSERT INTO ride_requests (rider_id, city_id, pickup_district_id, pickup_lat, pickup_lng,
                           dropoff_lat, dropoff_lng, vehicle_type, requested_at) VALUES
    (1, 1, 1, 41.39, 2.16, 41.40, 2.17, 'car', now() - interval '30 min'),  -- request 1
    (1, 1, 1, 41.39, 2.16, 41.41, 2.18, 'car', now() - interval '20 min'),  -- request 2
    (1, 1, 1, 41.39, 2.16, 41.42, 2.19, 'car', now() - interval '10 min');  -- request 3
UPDATE ride_requests SET status = 'accepted' WHERE request_id IN (1, 2);
INSERT INTO trips (request_id, driver_id, vehicle_id, vehicle_type, accepted_at)
    VALUES (1, 1, 1, 'car', now() - interval '29 min');                     -- trip 1

\o /dev/null
-- ---- reference data ------------------------------------------------
SELECT pg_temp.expect_fail('city: unknown timezone rejected',
  $q$INSERT INTO cities (name, country_code, currency, timezone) VALUES ('X','XX','EUR','Mars/Olympus')$q$);
SELECT pg_temp.expect_fail('city: currency must exist',
  $q$INSERT INTO cities (name, country_code, currency, timezone) VALUES ('X','XX','USD','UTC')$q$);
SELECT pg_temp.expect_fail('fx: EUR rate must be 1',
  $q$INSERT INTO fx_rates VALUES ('2026-01-01','EUR',1.1)$q$);
SELECT pg_temp.expect_fail('fx: rate must be > 0',
  $q$INSERT INTO fx_rates VALUES ('2026-01-01','SGD',0)$q$);
SELECT pg_temp.expect_fail('fx: one rate per currency per day',
  $q$INSERT INTO fx_rates VALUES ('2026-01-01','SGD',0.69),('2026-01-01','SGD',0.70)$q$);
SELECT pg_temp.expect_fail('district: name unique per city',
  $q$INSERT INTO districts (city_id,name,center_lat,center_lng) VALUES (1,'Eixample',41.4,2.1)$q$);

-- ---- people & vehicles ---------------------------------------------
SELECT pg_temp.expect_fail('rider: email unique, case-insensitive',
  $q$INSERT INTO riders (full_name,email,phone,home_city_id) VALUES ('B','ANA@example.com','+34600000009',1)$q$);
SELECT pg_temp.expect_fail('rider: phone must be E.164',
  $q$INSERT INTO riders (full_name,email,phone,home_city_id) VALUES ('B','b@example.com','600 000',1)$q$);
SELECT pg_temp.expect_fail('vehicle: scooter has exactly 1 seat',
  $q$INSERT INTO vehicles (driver_id,vehicle_type,plate,model,seats) VALUES (1,'scooter','S-9','Vespa',2)$q$);
SELECT pg_temp.expect_fail('vehicle: plate unique',
  $q$INSERT INTO vehicles (driver_id,vehicle_type,plate,model,seats) VALUES (2,'car','1234-ABC','Fiat',4)$q$);

-- ---- ride requests -------------------------------------------------
SELECT pg_temp.expect_fail('request: district must belong to request city',
  $q$INSERT INTO ride_requests (rider_id,city_id,pickup_district_id,pickup_lat,pickup_lng,dropoff_lat,dropoff_lng,vehicle_type)
     VALUES (1,1,2,41.39,2.16,41.40,2.17,'car')$q$);
SELECT pg_temp.expect_fail('request: latitude in range',
  $q$INSERT INTO ride_requests (rider_id,city_id,pickup_district_id,pickup_lat,pickup_lng,dropoff_lat,dropoff_lng,vehicle_type)
     VALUES (1,1,1,141.39,2.16,41.40,2.17,'car')$q$);
SELECT pg_temp.expect_fail('request: cancelled needs closed_at',
  $q$UPDATE ride_requests SET status='cancelled' WHERE request_id=3$q$);
SELECT pg_temp.expect_fail('request: accepted -> open is illegal',
  $q$UPDATE ride_requests SET status='open' WHERE request_id=1$q$);

-- ---- trips ---------------------------------------------------------
SELECT pg_temp.expect_fail('trip: second trip for same request (UNIQUE)',
  $q$INSERT INTO trips (request_id,driver_id,vehicle_id,vehicle_type) VALUES (1,2,2,'car')$q$);
SELECT pg_temp.expect_fail('trip: request must be accepted first',
  $q$INSERT INTO trips (request_id,driver_id,vehicle_id,vehicle_type) VALUES (3,2,2,'car')$q$);
SELECT pg_temp.expect_fail('trip: driver already has an active trip',
  $q$INSERT INTO trips (request_id,driver_id,vehicle_id,vehicle_type) VALUES (2,1,1,'car')$q$);
SELECT pg_temp.expect_fail('trip: vehicle must belong to driver',
  $q$INSERT INTO trips (request_id,driver_id,vehicle_id,vehicle_type) VALUES (2,2,1,'car')$q$);
-- driver 2 is free; request 2 wants a car. Both ways of faking the type are caught:
SELECT pg_temp.expect_fail('trip: vehicle type must match request (trip says scooter)',
  $q$INSERT INTO trips (request_id,driver_id,vehicle_id,vehicle_type) VALUES (2,2,4,'scooter')$q$);
SELECT pg_temp.expect_fail('trip: vehicle type must match request (vehicle is scooter)',
  $q$INSERT INTO trips (request_id,driver_id,vehicle_id,vehicle_type) VALUES (2,2,4,'car')$q$);
SELECT pg_temp.expect_fail('trip: cancelled needs a reason',
  $q$UPDATE trips SET status='cancelled', cancelled_at=now() WHERE trip_id=1$q$);
SELECT pg_temp.expect_fail('trip: pickup before accept rejected',
  $q$UPDATE trips SET status='in_progress', picked_up_at=accepted_at - interval '1 min' WHERE trip_id=1$q$);
SELECT pg_temp.expect_fail('trip: accepted -> completed skips pickup',
  $q$UPDATE trips SET status='completed', picked_up_at=now()-interval '25 min', completed_at=now(), fare_local=12.5, distance_m=4000 WHERE trip_id=1$q$);
SELECT pg_temp.expect_fail('rating: trip not completed yet',
  $q$INSERT INTO trip_ratings (trip_id, score) VALUES (1, 5)$q$);

-- good path: pickup, complete, rate
SELECT pg_temp.expect_ok('trip: accepted -> in_progress',
  $q$UPDATE trips SET status='in_progress', picked_up_at=now()-interval '25 min' WHERE trip_id=1$q$);
SELECT pg_temp.expect_fail('trip: completed needs fare and distance',
  $q$UPDATE trips SET status='completed', completed_at=now()-interval '5 min' WHERE trip_id=1$q$);
SELECT pg_temp.expect_ok('trip: in_progress -> completed with fare',
  $q$UPDATE trips SET status='completed', completed_at=now()-interval '5 min', fare_local=12.50, distance_m=4200 WHERE trip_id=1$q$);
SELECT pg_temp.expect_fail('trip: completed is terminal',
  $q$UPDATE trips SET status='cancelled', cancelled_at=now(), cancel_reason_code='rider_changed_mind' WHERE trip_id=1$q$);
SELECT pg_temp.expect_fail('rating: score 1..5',
  $q$INSERT INTO trip_ratings (trip_id, score) VALUES (1, 6)$q$);
SELECT pg_temp.expect_ok('rating: completed trip can be rated',
  $q$INSERT INTO trip_ratings (trip_id, score) VALUES (1, 5)$q$);
SELECT pg_temp.expect_fail('rating: only once per trip',
  $q$INSERT INTO trip_ratings (trip_id, score) VALUES (1, 4)$q$);
SELECT pg_temp.expect_ok('trip: driver free again after completion',
  $q$INSERT INTO trips (request_id,driver_id,vehicle_id,vehicle_type) VALUES (2,1,1,'car')$q$);

-- ---- driver location snapshot --------------------------------------
SELECT pg_temp.expect_fail('location: offline driver cannot be available',
  $q$INSERT INTO driver_last_location VALUES (1, point(2.16,41.39), false, true, now())$q$);
SELECT pg_temp.expect_fail('location: lat/lng in range',
  $q$INSERT INTO driver_last_location VALUES (1, point(200,41.39), true, true, now())$q$);

\o
SELECT n AS "#", test, outcome FROM results ORDER BY n;
SELECT count(*) FILTER (WHERE outcome LIKE 'PASS%') AS passed,
       count(*) FILTER (WHERE outcome LIKE 'FAIL%') AS failed
FROM results;

ROLLBACK;
