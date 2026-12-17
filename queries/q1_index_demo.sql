-- =====================================================================
-- RideLoop D3: Q1 with the GiST index FORCED.
-- At 400 drivers the planner correctly prefers a seq scan + sort (cheaper
-- than an index walk over 400 rows). This file turns seq scans off for the
-- session ONLY, to show that the KNN index path works and what it costs.
-- It is a demonstration, not the real plan. Run after queries/indexes.sql:
--   psql -X -d rideloop -f queries/q1_index_demo.sql
-- =====================================================================
SET enable_seqscan = off;
EXPLAIN (ANALYZE, BUFFERS)
SELECT l.driver_id
FROM driver_last_location l
WHERE l.is_online AND l.is_available
  AND l.updated_at > now() - interval '60 seconds'
ORDER BY l.pos <-> point(2.1700, 41.3870)
LIMIT 50;
RESET enable_seqscan;
