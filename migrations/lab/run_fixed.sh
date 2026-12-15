#!/bin/sh
# Runs the FIXED migration on the lab DB while app v1 (pgbench) keeps writing,
# then tries to break it. Output: out/migration_lab/fixed_*.txt
# Prereq: lab DB built (see migrations/lab/README.md), no rider_id column yet.
set -e
cd "$(dirname "$0")/../.."
DB=${DB:-rideloop_mig}; D=out/migration_lab; L=migrations/lab
mkdir -p $D
STATS="SELECT n_tup_upd, n_tup_hot_upd, pg_size_pretty(pg_relation_size('trips')) AS heap, (SELECT count(*) FROM trips) AS trips FROM pg_stat_user_tables WHERE relname='trips'"

pgbench -n -c 1 -T 45 -P 5 -f $L/old_app.pgbench $DB > $D/fixed_pgbench.txt 2>&1 &
PG=$!
sleep 3
{ echo "### expand";   psql -X -d $DB -f $L/02_expand.sql
  echo "### backfill"; psql -X -d $DB -f $L/03_backfill.sql
  echo "### contract"; psql -X -d $DB -f $L/04_contract.sql; } > $D/fixed_up.txt 2>&1
wait $PG

{
echo "=== app v1 during the migration (pgbench) ==="
grep -E "progress|processed|failed|abort" $D/fixed_pgbench.txt
echo
echo "=== every trip's rider_id matches its request ==="
psql -X -d $DB -Atc "SELECT count(*) AS trips, count(*) FILTER (WHERE t.rider_id = r.rider_id) AS matching FROM trips t JOIN ride_requests r USING (request_id)"
echo
echo "=== re-run all three phases (idempotent?) ==="
for f in 02_expand 03_backfill 04_contract; do
  psql -X -q -v ON_ERROR_STOP=1 -d $DB -f $L/$f.sql >/dev/null 2>&1 && echo "$f: OK" || echo "$f: FAILED"
done
echo
echo "=== drift attempt: trips.rider_id = 999 ==="
psql -X -d $DB -c "UPDATE trips SET rider_id = 999 WHERE trip_id = 1" 2>&1 | grep -E "ERROR|UPDATE"
echo
echo "=== Q2 uses the new index ==="
psql -X -d $DB -c "EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF) SELECT trip_id, accepted_at, status FROM trips WHERE rider_id = 42 ORDER BY accepted_at DESC LIMIT 20" | grep -vE "^$"
echo
echo "=== way back: down, then up again ==="
psql -X -q -v ON_ERROR_STOP=1 -d $DB -f $L/02_down.sql >/dev/null 2>&1 && echo "down: OK"
psql -X -d $DB -Atc "SELECT 'rider_id column left: ' || count(*) FROM pg_attribute WHERE attrelid='trips'::regclass AND attname='rider_id' AND NOT attisdropped"
for f in 02_expand 03_backfill 04_contract; do
  psql -X -q -v ON_ERROR_STOP=1 -d $DB -f $L/$f.sql >/dev/null 2>&1 && echo "$f again: OK" || echo "$f again: FAILED"
done
} > $D/fixed_checks.txt 2>&1
cat $D/fixed_checks.txt
