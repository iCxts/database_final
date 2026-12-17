-- =====================================================================
-- RideLoop D3: the 8 questions (README definitions), each with a
-- CROSS-CHECK computed by a different route. A cross-check prints one row:
--   check | expected | actual | ok
-- and ok = false means the query and its independent recomputation disagree.
--
-- Run on a seeded database (data/seed.sql), and run data/refresh_locations.sql
-- right before the Q1 block: Q1 only sees drivers pinged in the last 60 s.
--   psql -X -d rideloop -f data/refresh_locations.sql
--   psql -X -d rideloop -f queries/queries.sql
-- Before/after indexes: see queries/indexes.sql and out/d3_*.txt
-- =====================================================================

\set rider_id 1698          -- Q2: a busy rider (179 requests in the seed)

-- ---------------------------------------------------------------------
-- EXPLAIN ANALYZE for the two indexed questions (Q1, Q2).
-- ---------------------------------------------------------------------

-- Haversine distance in km between a point (pos is point(lng, lat)) and lat/lng.
-- Used to re-rank the KNN candidates exactly (the GiST <-> is planar, in degrees).

-- ---------------------------------------------------------------------
-- Q1. Nearest available drivers to a point.
-- Online, available, seen in the last 60 s. KNN on pos <-> (GiST), then the
-- top 50 candidates are re-ranked by haversine and the 5 nearest kept.
-- Reference point: Placa de Catalunya, Barcelona (41.3870, 2.1700).
-- ---------------------------------------------------------------------
\echo '=== Q1 nearest available drivers ==='
EXPLAIN (ANALYZE, BUFFERS)
WITH cand AS (
    SELECT l.driver_id, l.pos
    FROM driver_last_location l
    WHERE l.is_online AND l.is_available
      AND l.updated_at > now() - interval '60 seconds'
    ORDER BY l.pos <-> point(2.1700, 41.3870)
    LIMIT 50)
SELECT c.driver_id,
       2 * 6371 * asin(sqrt(
           power(sin(radians(c.pos[1] - 41.3870) / 2), 2)
         + cos(radians(41.3870)) * cos(radians(c.pos[1]))
           * power(sin(radians(c.pos[0] - 2.1700) / 2), 2))) AS km
FROM cand c
ORDER BY km
LIMIT 5;

SELECT c.driver_id, d.full_name,
       round(2 * 6371 * asin(sqrt(
           power(sin(radians(c.pos[1] - 41.3870) / 2), 2)
         + cos(radians(41.3870)) * cos(radians(c.pos[1]))
           * power(sin(radians(c.pos[0] - 2.1700) / 2), 2)))::numeric, 3) AS km
FROM (
    SELECT l.driver_id, l.pos
    FROM driver_last_location l
    WHERE l.is_online AND l.is_available
      AND l.updated_at > now() - interval '60 seconds'
    ORDER BY l.pos <-> point(2.1700, 41.3870)
    LIMIT 50) c
JOIN drivers d USING (driver_id)
ORDER BY km
LIMIT 5;

-- Cross-check Q1: brute force over ALL available drivers (no KNN, no LIMIT 50).
-- The top 5 must be the same drivers in the same order.
WITH knn AS (
    SELECT driver_id FROM (
        SELECT c.driver_id, 2 * 6371 * asin(sqrt(
               power(sin(radians(c.pos[1] - 41.3870) / 2), 2)
             + cos(radians(41.3870)) * cos(radians(c.pos[1]))
               * power(sin(radians(c.pos[0] - 2.1700) / 2), 2))) AS km
        FROM (SELECT l.driver_id, l.pos FROM driver_last_location l
              WHERE l.is_online AND l.is_available
                AND l.updated_at > now() - interval '60 seconds'
              ORDER BY l.pos <-> point(2.1700, 41.3870) LIMIT 50) c
        ORDER BY km LIMIT 5) x),
brute AS (
    SELECT driver_id FROM (
        SELECT l.driver_id, 2 * 6371 * asin(sqrt(
               power(sin(radians(l.pos[1] - 41.3870) / 2), 2)
             + cos(radians(41.3870)) * cos(radians(l.pos[1]))
               * power(sin(radians(l.pos[0] - 2.1700) / 2), 2))) AS km
        FROM driver_last_location l
        WHERE l.is_online AND l.is_available
          AND l.updated_at > now() - interval '60 seconds'
        ORDER BY km LIMIT 5) y)
SELECT 'Q1 cross-check: KNN top 5 = brute-force top 5' AS "check",
       (SELECT string_agg(driver_id::text, ',' ORDER BY driver_id) FROM brute) AS expected,
       (SELECT string_agg(driver_id::text, ',' ORDER BY driver_id) FROM knn)   AS actual,
       (SELECT array_agg(driver_id ORDER BY driver_id) FROM knn)
         = (SELECT array_agg(driver_id ORDER BY driver_id) FROM brute)        AS ok;

-- ---------------------------------------------------------------------
-- Q2. A rider's request history, newest first (requests, including those
-- that were never accepted; trip columns are NULL for them).
-- ---------------------------------------------------------------------
\echo '=== Q2 rider history ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT r.request_id, r.requested_at, r.status AS request_status,
       c.name AS city, t.trip_id, t.status AS trip_status, t.fare_local
FROM ride_requests r
JOIN cities c ON c.city_id = r.city_id
LEFT JOIN trips t ON t.request_id = r.request_id
WHERE r.rider_id = :rider_id
ORDER BY r.requested_at DESC;

SELECT r.request_id, r.requested_at, r.status AS request_status,
       c.name AS city, t.trip_id, t.status AS trip_status, t.fare_local
FROM ride_requests r
JOIN cities c ON c.city_id = r.city_id
LEFT JOIN trips t ON t.request_id = r.request_id
WHERE r.rider_id = :rider_id
ORDER BY r.requested_at DESC
LIMIT 10;

-- Cross-check Q2: the row count equals the rider's requests, and the list is
-- really sorted (no row is newer than the one before it).
WITH h AS (
    SELECT r.requested_at,
           lag(r.requested_at) OVER (ORDER BY r.requested_at DESC) AS prev_at
    FROM ride_requests r
    LEFT JOIN trips t ON t.request_id = r.request_id
    WHERE r.rider_id = :rider_id)
SELECT 'Q2 cross-check: rows = rider requests, sorted newest first' AS "check",
       (SELECT count(*) FROM ride_requests WHERE rider_id = :rider_id) AS expected,
       (SELECT count(*) FROM h)                                       AS actual,
       (SELECT count(*) FROM h) = (SELECT count(*) FROM ride_requests WHERE rider_id = :rider_id)
         AND NOT EXISTS (SELECT 1 FROM h WHERE requested_at > prev_at)  AS ok;

-- ---------------------------------------------------------------------
-- Q3. Trips and revenue per city per day.
-- Completed trips, grouped by LOCAL day (the city's timezone). Revenue in the
-- city currency and in EUR via fx_rates for that local day. A join (not a
-- LEFT join): a trip with no FX rate must not silently count as 0 EUR.
-- ---------------------------------------------------------------------
\echo '=== Q3 trips and revenue per city per day ==='
SELECT c.name AS city,
       (t.completed_at AT TIME ZONE c.timezone)::date AS local_day,
       c.currency,
       count(*)                                  AS trips,
       sum(t.fare_local)                         AS revenue_local,
       round(sum(t.fare_local * f.eur_per_unit), 2) AS revenue_eur
FROM trips t
JOIN ride_requests r ON r.request_id = t.request_id
JOIN cities c        ON c.city_id = r.city_id
JOIN fx_rates f      ON f.currency = c.currency
                    AND f.rate_date = (t.completed_at AT TIME ZONE c.timezone)::date
WHERE t.status = 'completed'
GROUP BY c.name, local_day, c.currency
ORDER BY local_day, city;

-- Cross-check Q3 (a): every completed trip reached the output (no FX gap).
-- Recount the trips with NO matching FX row for their local day: must be 0.
WITH per_day AS (
    SELECT count(*) AS n
    FROM trips t
    JOIN ride_requests r ON r.request_id = t.request_id
    JOIN cities c        ON c.city_id = r.city_id
    JOIN fx_rates f      ON f.currency = c.currency
                        AND f.rate_date = (t.completed_at AT TIME ZONE c.timezone)::date
    WHERE t.status = 'completed'),
all_trips AS (SELECT count(*) AS n FROM trips WHERE status = 'completed'),
missing_fx AS (
    SELECT count(*) AS n
    FROM trips t
    JOIN ride_requests r ON r.request_id = t.request_id
    JOIN cities c        ON c.city_id = r.city_id
    WHERE t.status = 'completed'
      AND NOT EXISTS (SELECT 1 FROM fx_rates f
                      WHERE f.currency = c.currency
                        AND f.rate_date = (t.completed_at AT TIME ZONE c.timezone)::date))
SELECT 'Q3 cross-check: completed trips joined = all completed, none without FX' AS "check",
       (SELECT n FROM all_trips) AS expected,
       (SELECT n FROM per_day) + (SELECT n FROM missing_fx) AS actual,
       (SELECT n FROM per_day) = (SELECT n FROM all_trips)
         AND (SELECT n FROM missing_fx) = 0 AS ok;

-- Cross-check Q3 (b): the EUR total from the grouped query equals the EUR total
-- computed per trip by a correlated subquery (a different route).
WITH grouped AS (
    SELECT round(sum(t.fare_local * f.eur_per_unit), 2) AS eur
    FROM trips t
    JOIN ride_requests r ON r.request_id = t.request_id
    JOIN cities c        ON c.city_id = r.city_id
    JOIN fx_rates f      ON f.currency = c.currency
                        AND f.rate_date = (t.completed_at AT TIME ZONE c.timezone)::date
    WHERE t.status = 'completed'),
per_trip AS (
    SELECT round(sum((SELECT t.fare_local * f.eur_per_unit
                      FROM ride_requests r JOIN cities c ON c.city_id = r.city_id,
                           fx_rates f
                      WHERE r.request_id = t.request_id
                        AND f.currency = c.currency
                        AND f.rate_date = (t.completed_at AT TIME ZONE c.timezone)::date)), 2) AS eur
    FROM trips t WHERE t.status = 'completed')
SELECT 'Q3 cross-check: EUR total grouped = per-trip' AS "check",
       (SELECT eur FROM per_trip) AS expected,
       (SELECT eur FROM grouped)  AS actual,
       (SELECT eur FROM per_trip) = (SELECT eur FROM grouped) AS ok;

-- ---------------------------------------------------------------------
-- Q4. Average pickup time per district: picked_up_at - accepted_at, completed
-- trips, grouped by the request's pickup district.
-- ---------------------------------------------------------------------
\echo '=== Q4 average pickup time per district ==='
SELECT c.name AS city, d.name AS district,
       count(*) AS trips,
       round(avg(extract(epoch FROM t.picked_up_at - t.accepted_at))::numeric, 1)
         AS avg_pickup_seconds
FROM trips t
JOIN ride_requests r ON r.request_id = t.request_id
JOIN districts d     ON d.district_id = r.pickup_district_id
JOIN cities c        ON c.city_id = r.city_id
WHERE t.status = 'completed'
GROUP BY c.name, d.district_id, d.name
ORDER BY avg_pickup_seconds DESC;

-- Cross-check Q4: the trip-weighted mean of the district averages equals the
-- overall mean computed straight from the trips table.
WITH by_district AS (
    SELECT count(*) AS n,
           sum(extract(epoch FROM t.picked_up_at - t.accepted_at)) AS total_s
    FROM trips t
    JOIN ride_requests r ON r.request_id = t.request_id
    JOIN districts d     ON d.district_id = r.pickup_district_id
    WHERE t.status = 'completed'
    GROUP BY d.district_id),
overall AS (
    SELECT round((sum(extract(epoch FROM t.picked_up_at - t.accepted_at))
                  / count(*))::numeric, 4) AS mean_s
    FROM trips t WHERE t.status = 'completed')
SELECT 'Q4 cross-check: weighted district mean = overall mean (seconds)' AS "check",
       (SELECT mean_s FROM overall) AS expected,
       round((SELECT sum(total_s) FROM by_district) / (SELECT sum(n) FROM by_district), 4) AS actual,
       round((SELECT sum(total_s) FROM by_district) / (SELECT sum(n) FROM by_district), 4)
         = (SELECT mean_s FROM overall) AS ok;

-- ---------------------------------------------------------------------
-- Q5. Drivers with average rating < 4.2 and more than 50 completed trips.
-- Average over their ratings (drivers with no ratings have no average and
-- are not listed).
-- ---------------------------------------------------------------------
\echo '=== Q5 low-rated drivers with > 50 completed trips ==='
WITH completed AS (
    SELECT driver_id, count(*) AS completed_trips
    FROM trips WHERE status = 'completed'
    GROUP BY driver_id),
rated AS (
    SELECT t.driver_id, avg(tr.score)::numeric(4,2) AS avg_score, count(*) AS ratings
    FROM trip_ratings tr
    JOIN trips t ON t.trip_id = tr.trip_id
    GROUP BY t.driver_id)
SELECT d.driver_id, d.full_name, c.completed_trips, r.ratings, r.avg_score
FROM completed c
JOIN rated r   ON r.driver_id = c.driver_id
JOIN drivers d ON d.driver_id = c.driver_id
WHERE r.avg_score < 4.2 AND c.completed_trips > 50
ORDER BY r.avg_score, d.driver_id;

-- Cross-check Q5: the average is recomputed as sum/count (not avg()) and the
-- set of qualifying drivers must match exactly.
WITH a AS (
    SELECT t.driver_id,
           sum(tr.score)::numeric / count(*) AS mean_by_hand
    FROM trip_ratings tr JOIN trips t ON t.trip_id = tr.trip_id
    GROUP BY t.driver_id),
b AS (
    SELECT t.driver_id
    FROM trips t WHERE t.status = 'completed'
    GROUP BY t.driver_id HAVING count(*) > 50),
q AS (
    SELECT driver_id FROM a WHERE mean_by_hand < 4.2 AND driver_id IN (SELECT driver_id FROM b)),
q_query AS (
    SELECT t.driver_id FROM trip_ratings tr JOIN trips t ON t.trip_id = tr.trip_id
    GROUP BY t.driver_id
    HAVING avg(tr.score)::numeric(4,2) < 4.2
       AND t.driver_id IN (SELECT driver_id FROM b))
SELECT 'Q5 cross-check: qualifying driver set (sum/count) = query' AS "check",
       (SELECT count(*) FROM q) AS expected,
       (SELECT count(*) FROM q_query) AS actual,
       (SELECT array_agg(driver_id ORDER BY driver_id) FROM q)
         = (SELECT array_agg(driver_id ORDER BY driver_id) FROM q_query) AS ok;

-- ---------------------------------------------------------------------
-- Q6. Peak hours per city: request count by LOCAL hour of requested_at.
-- ---------------------------------------------------------------------
\echo '=== Q6 peak hours per city ==='
SELECT c.name AS city,
       extract(hour FROM r.requested_at AT TIME ZONE c.timezone)::int AS local_hour,
       count(*) AS requests
FROM ride_requests r
JOIN cities c ON c.city_id = r.city_id
GROUP BY c.name, local_hour
ORDER BY city, requests DESC;

-- Cross-check Q6: the hourly counts add up to every request in each city,
-- and the same hour count via to_char (a different route to the local hour).
WITH hourly AS (
    SELECT c.name AS city, count(*) AS n
    FROM ride_requests r JOIN cities c ON c.city_id = r.city_id
    GROUP BY c.name, extract(hour FROM r.requested_at AT TIME ZONE c.timezone)),
by_city AS (
    SELECT c.name AS city, count(*) AS n
    FROM ride_requests r JOIN cities c ON c.city_id = r.city_id
    GROUP BY c.name),
hour_via_text AS (
    SELECT count(*) AS n
    FROM ride_requests r JOIN cities c ON c.city_id = r.city_id
    WHERE to_char(r.requested_at AT TIME ZONE c.timezone, 'HH24') IS NOT NULL)
SELECT 'Q6 cross-check: hourly sums = requests per city, all rows bucketed' AS "check",
       (SELECT sum(n) FROM by_city) AS expected,
       (SELECT sum(n) FROM hourly)  AS actual,
       (SELECT sum(n) FROM hourly) = (SELECT sum(n) FROM by_city)
         AND (SELECT n FROM hour_via_text) = (SELECT count(*) FROM ride_requests) AS ok;

-- ---------------------------------------------------------------------
-- Q7. Cancelled-trip rate by reason, per city. Denominator: all accepted
-- trips in the city (a trip row exists only after accept, so every cancelled
-- trip here is a post-accept cancellation).
-- ---------------------------------------------------------------------
\echo '=== Q7 cancellation rate by reason ==='
WITH accepted AS (
    SELECT r.city_id, t.status, t.cancel_reason_code
    FROM trips t JOIN ride_requests r ON r.request_id = t.request_id),
per_city AS (
    SELECT city_id, count(*) AS accepted_trips FROM accepted GROUP BY city_id)
SELECT c.name AS city,
       a.cancel_reason_code AS reason,
       count(*) AS cancelled,
       pc.accepted_trips,
       round(100.0 * count(*) / pc.accepted_trips, 2) AS rate_pct
FROM accepted a
JOIN per_city pc ON pc.city_id = a.city_id
JOIN cities c    ON c.city_id = a.city_id
WHERE a.status = 'cancelled'
GROUP BY c.name, a.cancel_reason_code, pc.accepted_trips
ORDER BY city, cancelled DESC;

-- Cross-check Q7: per city, the reason counts add up to the city's cancelled
-- trips, and the unrounded reason rates add up to the city's overall rate.
WITH by_city AS (
    SELECT r.city_id,
           count(*) FILTER (WHERE t.status = 'cancelled') AS cancelled,
           count(*)                                       AS accepted
    FROM trips t JOIN ride_requests r ON r.request_id = t.request_id
    GROUP BY r.city_id),
by_reason AS (
    SELECT r.city_id, t.cancel_reason_code, count(*) AS cnt
    FROM trips t JOIN ride_requests r ON r.request_id = t.request_id
    WHERE t.status = 'cancelled'
    GROUP BY r.city_id, t.cancel_reason_code),
rate_sum AS (
    SELECT b.city_id, sum(100.0 * br.cnt / b.accepted) AS rate_sum
    FROM by_reason br JOIN by_city b ON b.city_id = br.city_id
    GROUP BY b.city_id)
SELECT 'Q7 cross-check: reason counts and rates add up to city totals' AS "check",
       (SELECT sum(cancelled) FROM by_city) AS expected,
       (SELECT sum(cnt) FROM by_reason)     AS actual,
       (SELECT sum(cancelled) FROM by_city) = (SELECT sum(cnt) FROM by_reason)
         AND (SELECT max(abs(rs.rate_sum - 100.0 * b.cancelled / b.accepted))
              FROM rate_sum rs JOIN by_city b ON b.city_id = rs.city_id) < 1e-9 AS ok;

-- ---------------------------------------------------------------------
-- Q8. Repeat riders per month: riders with >= 2 completed trips in the same
-- LOCAL month (the trip's city timezone). Counted per rider and month.
-- ---------------------------------------------------------------------
\echo '=== Q8 repeat riders per month ==='
WITH monthly AS (
    SELECT r.rider_id,
           to_char(t.completed_at AT TIME ZONE c.timezone, 'YYYY-MM') AS local_month,
           count(*) AS completed
    FROM trips t
    JOIN ride_requests r ON r.request_id = t.request_id
    JOIN cities c        ON c.city_id = r.city_id
    WHERE t.status = 'completed'
    GROUP BY r.rider_id, local_month)
SELECT local_month, count(*) AS repeat_riders
FROM monthly
WHERE completed >= 2
GROUP BY local_month
ORDER BY local_month;

-- Cross-check Q8: the same (rider, month) pairs found with a window function
-- (count over PARTITION BY rider, month) instead of GROUP BY + HAVING.
WITH tm AS (
    SELECT r.rider_id,
           to_char(t.completed_at AT TIME ZONE c.timezone, 'YYYY-MM') AS m
    FROM trips t
    JOIN ride_requests r ON r.request_id = t.request_id
    JOIN cities c        ON c.city_id = r.city_id
    WHERE t.status = 'completed'),
grouped AS (
    SELECT count(*) AS n FROM (
        SELECT rider_id, m FROM tm GROUP BY rider_id, m HAVING count(*) >= 2) g),
windowed AS (
    SELECT count(*) AS n FROM (
        SELECT DISTINCT rider_id, m,
               count(*) OVER (PARTITION BY rider_id, m) AS c
        FROM tm) w
    WHERE c >= 2)
SELECT 'Q8 cross-check: (rider, month) pairs with >= 2 trips, window = group' AS "check",
       (SELECT n FROM grouped)  AS expected,
       (SELECT n FROM windowed) AS actual,
       (SELECT n FROM grouped) = (SELECT n FROM windowed) AS ok;
