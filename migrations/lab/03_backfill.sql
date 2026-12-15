-- =====================================================================
-- FIXED migration, phase 2/3: BACKFILL. Safe while app v1 is running.
-- Restartable: only touches rows that are still NULL.
-- Disk: measured heap growth 124 MB -> 266 MB on 1M trips (updates are
-- NOT HOT: bulk-loaded pages have no free space). Needs ~2.2x table size free;
-- the VACUUM at the end makes the dead space reusable (it does not shrink the file).
-- Run in psql autocommit mode (COMMIT inside DO, VACUUM).
-- =====================================================================
\set ON_ERROR_STOP 1
\timing on
SET lock_timeout = '3s';

DO $$
DECLARE
    batch_size constant int := 10000;
    cur    bigint;
    max_id bigint;
BEGIN
    SELECT coalesce(min(trip_id), 0) - 1, coalesce(max(trip_id), 0)
      INTO cur, max_id
      FROM trips WHERE rider_id IS NULL;
    WHILE cur < max_id LOOP
        UPDATE trips t
           SET rider_id = rr.rider_id
          FROM ride_requests rr
         WHERE rr.request_id = t.request_id
           AND t.trip_id >  cur
           AND t.trip_id <= cur + batch_size
           AND t.rider_id IS NULL;
        cur := cur + batch_size;
        COMMIT;
        PERFORM pg_sleep(0.05);
    END LOOP;
END $$;

SELECT count(*) AS null_rider_ids FROM trips WHERE rider_id IS NULL;   -- must be 0

VACUUM (ANALYZE) trips;
