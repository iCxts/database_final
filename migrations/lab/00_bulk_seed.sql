-- =====================================================================
-- Migration lab: bulk data so the migration runs against 1M trips.
-- NOT the D3 seed (that one is realistic and smaller); this is volume only.
--   createdb rideloop_mig
--   psql -v ON_ERROR_STOP=1 -d rideloop_mig -f schema/schema.sql
--   psql -v ON_ERROR_STOP=1 -d rideloop_mig -f migrations/lab/00_bulk_seed.sql
-- =====================================================================
\timing on

INSERT INTO districts (city_id, name, center_lat, center_lng) VALUES
    (1, 'Eixample',      41.3888,   2.1590), (1, 'Gracia',     41.4036,   2.1569),
    (1, 'Sants',         41.3755,   2.1340), (1, 'Sant Marti', 41.4106,   2.2022),
    (2, 'Orchard',        1.3048, 103.8318), (2, 'Tampines',    1.3496, 103.9568),
    (2, 'Jurong East',    1.3329, 103.7436), (2, 'Bugis',       1.3006, 103.8559);

INSERT INTO riders (full_name, email, phone, home_city_id)
SELECT 'Rider ' || i, 'rider' || i || '@example.com',
       '+3460' || lpad(i::text, 7, '0'), 1 + (i % 2)
FROM generate_series(1, 50000) i;

INSERT INTO drivers (full_name, email, phone, license_no, city_id, status)
SELECT 'Driver ' || i, 'driver' || i || '@example.com',
       '+3470' || lpad(i::text, 7, '0'), 'L-' || i, 1 + (i % 2), 'active'
FROM generate_series(1, 4000) i;

-- vehicle_id = driver_id; even drivers drive cars, odd drivers scooters
INSERT INTO vehicles (driver_id, vehicle_type, plate, model, seats)
SELECT i, CASE WHEN i % 2 = 0 THEN 'car' ELSE 'scooter' END,
       'P-' || i, CASE WHEN i % 2 = 0 THEN 'Toyota Corolla' ELSE 'Vespa' END,
       CASE WHEN i % 2 = 0 THEN 4 ELSE 1 END
FROM generate_series(1, 4000) i;

-- 1,000,000 requests, all accepted (each gets a trip below).
-- Request i will be served by driver d = (i % 4000) + 1, so its type matches d's vehicle.
INSERT INTO ride_requests (rider_id, city_id, pickup_district_id,
                           pickup_lat, pickup_lng, dropoff_lat, dropoff_lng,
                           vehicle_type, requested_at, status)
SELECT 1 + (i % 50000),
       CASE WHEN dist <= 4 THEN 1 ELSE 2 END,
       dist,
       d.center_lat + 0.01, d.center_lng + 0.01,
       d.center_lat - 0.02, d.center_lng - 0.02,
       CASE WHEN ((i % 4000) + 1) % 2 = 0 THEN 'car' ELSE 'scooter' END,
       now() - make_interval(mins => i % 262800) - interval '1 hour',  -- spread over ~6 months
       'accepted'
FROM generate_series(1, 1000000) i
CROSS JOIN LATERAL (SELECT 1 + (i % 8) AS dist) x
JOIN districts d ON d.district_id = x.dist;

-- 1,000,000 trips: 90% completed, 10% cancelled; none active, so the
-- one-active-trip-per-driver index is never hit.
INSERT INTO trips (request_id, driver_id, vehicle_id, vehicle_type, status,
                   accepted_at, picked_up_at, completed_at, cancelled_at,
                   cancel_reason_code, distance_m, fare_local)
SELECT r.request_id, dv, dv, r.vehicle_type,
       CASE WHEN r.request_id % 10 = 0 THEN 'cancelled' ELSE 'completed' END,
       r.requested_at + interval '1 min',
       CASE WHEN r.request_id % 10 = 0 THEN NULL ELSE r.requested_at + interval '7 min' END,
       CASE WHEN r.request_id % 10 = 0 THEN NULL ELSE r.requested_at + interval '25 min' END,
       CASE WHEN r.request_id % 10 = 0 THEN r.requested_at + interval '3 min' END,
       CASE WHEN r.request_id % 10 = 0 THEN 'rider_changed_mind' END,
       CASE WHEN r.request_id % 10 = 0 THEN NULL ELSE 1000 + (r.request_id % 9000)::int END,
       CASE WHEN r.request_id % 10 = 0 THEN NULL ELSE round(5 + (r.request_id % 3000) / 100.0, 2) END
FROM ride_requests r
CROSS JOIN LATERAL (SELECT ((r.request_id % 4000) + 1)::int AS dv) x;

ANALYZE;

SELECT (SELECT count(*) FROM ride_requests) AS requests,
       (SELECT count(*) FROM trips)         AS trips,
       pg_size_pretty(pg_total_relation_size('trips')) AS trips_size;
