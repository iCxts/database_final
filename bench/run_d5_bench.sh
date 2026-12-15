#!/bin/sh
# D5 measurements: Postgres-only vs Redis GEO for 2,000 drivers x 1 ping / 5 s (= 400 writes/s).
# Needs: lab DB rideloop_mig (migrations/lab/README.md) and the Redis container (redis/docker-compose.yml).
set -e
cd "$(dirname "$0")"
DB=${DB:-rideloop_mig}
OUT=../out/d5_bench.txt
: > $OUT
log() { echo "$@" | tee -a $OUT; }

log "=== A. Postgres only: driver_last_location UPSERT, GiST index on pos ==="
psql -X -q -d $DB <<'SQL'
TRUNCATE driver_last_location;
INSERT INTO driver_last_location SELECT i, point(2.17, 41.39), true, true, now() FROM generate_series(1,2000) i;
CREATE INDEX IF NOT EXISTS dll_pos_gist ON driver_last_location USING gist (pos);
VACUUM ANALYZE driver_last_location;
SELECT pg_stat_reset();
SQL
size() { psql -X -Atd $DB -c "SELECT pg_size_pretty(pg_relation_size('driver_last_location')) || ' heap, ' || pg_size_pretty(pg_relation_size('dll_pos_gist')) || ' gist'"; }
log "size before: $(size)"
LSN0=$(psql -X -Atd $DB -c "SELECT pg_current_wal_lsn()")
log "-- A1: at the real rate, 400 pings/s for 30 s (pgbench -R 400)"
pgbench -n -c 4 -j 2 -R 400 -T 30 -f d5_pg_ping.pgbench $DB 2>&1 | grep -E "processed|latency average|latency stddev|tps" | tee -a $OUT
LSN1=$(psql -X -Atd $DB -c "SELECT pg_current_wal_lsn()")
psql -X -Atd $DB -c "SELECT 'WAL in 30 s: ' || pg_size_pretty(pg_wal_lsn_diff('$LSN1','$LSN0')) || ' = ' || round(pg_wal_lsn_diff('$LSN1','$LSN0') / 12000.0) || ' bytes/ping -> ' || pg_size_pretty((pg_wal_lsn_diff('$LSN1','$LSN0') / 30 * 86400)::bigint) || ' WAL per day'" | tee -a $OUT
psql -X -Atd $DB -c "SELECT 'updates ' || n_tup_upd || ', HOT ' || n_tup_hot_upd || ', dead tuples ' || n_dead_tup FROM pg_stat_user_tables WHERE relname='driver_last_location'" | tee -a $OUT
log "size after 12k pings: $(size)"
log "-- A2: capacity, as fast as possible for 15 s (8 clients)"
pgbench -n -c 8 -j 4 -T 15 -f d5_pg_ping.pgbench $DB 2>&1 | grep -E "processed|latency average|tps" | tee -a $OUT
log "size after capacity run: $(size)"
log ""

log "=== B. Redis GEO ==="
R="docker exec rideloop-redis"
$R redis-cli FLUSHALL >/dev/null
log "-- B1: GEOADD capacity (200k pings, 2,000 random drivers, 8 clients)"
$R redis-benchmark -q -n 200000 -c 8 -r 2000 GEOADD geo:available:bcn 2.17 41.39 driver:__rand_int__ 2>&1 | tr '\r' '\n' | grep -v "^$" | tail -1 | tee -a $OUT
log "-- B2: GEOSEARCH nearest 10 within 3 km (100k searches)"
$R redis-benchmark -q -n 100000 -c 8 GEOSEARCH geo:available:bcn FROMLONLAT 2.17 41.39 BYRADIUS 3 km ASC COUNT 10 2>&1 | tr '\r' '\n' | grep -v "^$" | tail -1 | tee -a $OUT
log "members: $($R redis-cli ZCARD geo:available:bcn), memory of GEO key: $($R redis-cli MEMORY USAGE geo:available:bcn) bytes"
log ""

log "=== C. Check AI log entry 2: can a GEO member expire on its own? ==="
$R redis-cli GEOADD geo:available:bcn 2.17 41.39 driver:42 >/dev/null
$R redis-cli SET hb:driver:42 1 EX 2 >/dev/null
log "EXPIRE on the member name (not a key): $($R redis-cli EXPIRE driver:42 2)   (0 = no such key)"
sleep 3
log "heartbeat key after 3 s: EXISTS = $($R redis-cli EXISTS hb:driver:42)"
log "driver:42 still in GEO set: $($R redis-cli GEOPOS geo:available:bcn driver:42 | head -1)"
log "=> member survives its heartbeat; a sweeper must ZREM it"
