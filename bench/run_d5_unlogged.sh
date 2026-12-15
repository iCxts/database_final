#!/bin/sh
# D5 extra option: the same ping workload on an UNLOGGED copy of driver_last_location.
set -e
cd "$(dirname "$0")"
DB=${DB:-rideloop_mig}; OUT=../out/d5_bench.txt
log() { echo "$@" | tee -a $OUT; }
log ""
log "=== D. Postgres UNLOGGED table (no WAL, emptied after a crash) ==="
psql -X -q -d $DB <<'SQL'
DROP TABLE IF EXISTS dll_unlogged;
CREATE UNLOGGED TABLE dll_unlogged (LIKE driver_last_location INCLUDING ALL);
ALTER TABLE dll_unlogged ADD FOREIGN KEY (driver_id) REFERENCES drivers (driver_id);
INSERT INTO dll_unlogged SELECT i, point(2.17, 41.39), true, true, now() FROM generate_series(1,2000) i;
CREATE INDEX dll_unlogged_gist ON dll_unlogged USING gist (pos);
VACUUM ANALYZE dll_unlogged;
SQL
log "FK from UNLOGGED table to a permanent table: allowed"
psql -X -q -d $DB -c "CHECKPOINT"; sleep 5
sed 's/driver_last_location/dll_unlogged/' d5_pg_ping.pgbench > /tmp/d5_unlogged.pgbench
LSN0=$(psql -X -Atd $DB -c "SELECT pg_current_wal_lsn()")
pgbench -n -c 4 -j 2 -R 400 -T 30 -f /tmp/d5_unlogged.pgbench $DB 2>&1 | grep -E "processed|latency average|tps" | tee -a $OUT
LSN1=$(psql -X -Atd $DB -c "SELECT pg_current_wal_lsn()")
psql -X -Atd $DB -c "SELECT 'WAL in 30 s: ' || pg_size_pretty(pg_wal_lsn_diff('$LSN1','$LSN0')) || ' (' || round(pg_wal_lsn_diff('$LSN1','$LSN0') / 12000.0) || ' bytes/ping)'" | tee -a $OUT
log ""
log "=== E. Q1 on Postgres: KNN over 2,000 drivers with GiST (fresh table, warm cache, 3rd run) ==="
psql -X -q -d $DB -c "TRUNCATE dll_unlogged" -c "INSERT INTO dll_unlogged SELECT i, point(2.17 + (random()-0.5)*0.1, 41.39 + (random()-0.5)*0.1), true, random() < 0.75, now() FROM generate_series(1,2000) i" -c "REINDEX TABLE dll_unlogged" -c "VACUUM ANALYZE dll_unlogged"
for i in 1 2; do psql -X -q -d $DB -c "SELECT driver_id FROM dll_unlogged WHERE is_available ORDER BY pos <-> point(2.17, 41.39) LIMIT 10" >/dev/null; done
psql -X -d $DB -c "EXPLAIN (ANALYZE, COSTS OFF) SELECT driver_id FROM dll_unlogged WHERE is_available ORDER BY pos <-> point(2.17, 41.39) LIMIT 10" | grep -E "Scan|Execution" | tee -a $OUT
