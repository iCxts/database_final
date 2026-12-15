-- =====================================================================
-- Rebuild the driver location snapshot "as of now" (stands in for the
-- 30-second flush from Redis). Run before demoing Q1:
--   psql -d rideloop -f data/refresh_locations.sql
-- driver_last_location is UNLOGGED, so it is EMPTY after an unclean restart:
-- this script re-inserts every row instead of only bumping updated_at.
-- Deterministic (setseed): the same drivers are online every run.
-- =====================================================================
BEGIN;
SELECT setseed(0.42);

DELETE FROM driver_last_location;

-- All random draws happen per row in the CTE. (A first version put random()
-- in a LATERAL subquery; Postgres evaluated it once, so ~100% were online.)
WITH base AS (
    SELECT d.driver_id, d.city_id, d.status,
           random() AS r_online, random() AS r_avail, random() AS r_lat,
           random() AS r_lng, random() AS r_age
    FROM drivers d
)
INSERT INTO driver_last_location (driver_id, pos, is_online, is_available, updated_at)
SELECT b.driver_id,
       -- within ~2 km of a district centre in the driver's city
       point(dist.center_lng + (b.r_lng - 0.5) * 0.04,
             dist.center_lat + (b.r_lat - 0.5) * 0.03),
       b.status = 'active' AND b.r_online < 0.6,
       b.status = 'active' AND b.r_online < 0.6 AND b.r_avail < 0.75
           AND NOT EXISTS (SELECT 1 FROM trips t
                           WHERE t.driver_id = b.driver_id
                             AND t.status IN ('accepted', 'in_progress')),
       now() - make_interval(secs => floor(b.r_age * 20)::int)   -- 0-20 s old
FROM base b
CROSS JOIN LATERAL (
    SELECT center_lat, center_lng FROM districts
    WHERE city_id = b.city_id
    ORDER BY md5(b.driver_id::text || name)      -- a stable "random" district per driver
    LIMIT 1) dist;

COMMIT;

SELECT c.name AS city,
       count(*) FILTER (WHERE l.is_online)    AS online,
       count(*) FILTER (WHERE l.is_available) AS available,
       max(now() - l.updated_at)              AS oldest_position
FROM driver_last_location l
JOIN drivers d USING (driver_id) JOIN cities c USING (city_id)
GROUP BY c.name ORDER BY c.name;
