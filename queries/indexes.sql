-- =====================================================================
-- RideLoop D3: performance indexes (applied AFTER the "before" run).
-- Enforcement indexes (unique / partial unique) are in schema/schema.sql.
--   psql -X -d rideloop -f queries/indexes.sql
-- Q1: GiST on pos, for KNN ORDER BY pos <-> point(...).
-- Q2: (rider_id, requested_at DESC), for one rider's history, newest first.
-- Nothing else: analytics questions (Q3-Q8) need materialised views or
-- DuckDB, not more indexes (README, D3 trade-offs).
-- =====================================================================

CREATE INDEX driver_last_location_pos_gist
    ON driver_last_location USING gist (pos);

CREATE INDEX ride_requests_rider_time_idx
    ON ride_requests (rider_id, requested_at DESC);

ANALYZE driver_last_location;
ANALYZE ride_requests;
