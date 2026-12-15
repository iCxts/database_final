#!/bin/sh
# D4 test: "one ride request is accepted by exactly one driver, even if three
# press Accept at once". Real concurrent psql sessions, released together by a
# barrier (an advisory lock held by a 4th session).
#   Part 1   3 drivers, 1 request
#   Part 1b  same, but the winner keeps its transaction open 2 s: the wait is visible
#   Part 2   stress: 200 requests x 3 drivers = 600 attempts, with timing evidence
#   Part 3   1 driver taps 3 requests at once (the 23505 path)
#   Part 4   driver suspended while accepting: v1 (bug) vs current statement
#   Part 5   the broken check-then-insert version, for contrast
# Usage: sh critical/race_test.sh   (from the repo root)  -> out/race_test.txt
set -e
cd "$(dirname "$0")/.."
DB=rideloop_d4
OUT=out/race_test.txt
TMP=$(mktemp -d)
mkdir -p out
dropdb --if-exists $DB 2>/dev/null; createdb $DB
psql -X -q -v ON_ERROR_STOP=1 -d $DB -f schema/schema.sql
psql -X -q -v ON_ERROR_STOP=1 -d $DB <<'SQL'
INSERT INTO districts (city_id, name, center_lat, center_lng) VALUES (1, 'Eixample', 41.3888, 2.1590);
INSERT INTO riders (full_name, email, phone, home_city_id)
SELECT 'Rider ' || i, 'r' || i || '@example.com', '+3460' || lpad(i::text, 7, '0'), 1
FROM generate_series(1, 210) i;
INSERT INTO drivers (full_name, email, phone, license_no, city_id, status)
SELECT 'Driver ' || i, 'd' || i || '@example.com', '+3470' || lpad(i::text, 7, '0'), 'L-' || i, 1, 'active'
FROM generate_series(1, 610) i;
INSERT INTO vehicles (driver_id, vehicle_type, plate, model, seats)            -- vehicle_id = driver_id
SELECT i, 'car', 'P-' || i, 'Seat Leon', 4 FROM generate_series(1, 610) i;
INSERT INTO ride_requests (rider_id, city_id, pickup_district_id, pickup_lat, pickup_lng,
                           dropoff_lat, dropoff_lng, vehicle_type)               -- request_id 1..210
SELECT i, 1, 1, 41.39, 2.16, 41.40, 2.17, 'car' FROM generate_series(1, 210) i;
-- test bookkeeping only (not part of the schema)
CREATE TABLE race_log (request_id bigint, driver_id int, released_at timestamptz,
                       finished_at timestamptz, won boolean);
SQL

barrier() {  # hold the barrier for $1 seconds; attempts queue behind it
  psql -X -q -d $DB -c "SELECT pg_advisory_lock(42), pg_sleep($1)" >/dev/null &
  sleep 0.3
}
attempt() {  # $1 request, $2 driver, $3 statement file: wait at barrier, accept, log timing
  psql -X -q -d $DB -v request_id=$1 -v driver_id=$2 -v vehicle_id=$2 <<SQL 2>&1
\pset tuples_only on
SELECT pg_advisory_lock_shared(42) \gset
SELECT clock_timestamp() AS released \gset
\i ${3:-critical/accept_ride.sql}
INSERT INTO race_log SELECT $1, $2, :'released', clock_timestamp(),
       EXISTS (SELECT 1 FROM trips WHERE request_id = $1 AND driver_id = $2);
SQL
}
show() {  # print one attempt's outcome
  if grep -q 'ERROR' $1; then echo "  driver $2: ERROR $(grep -o 'violates[^"]*"[^"]*"' $1 | head -1)"
  elif grep -qE "\| +$3 +\| +$2 +\|" $1; then echo "  driver $2: WON (1 trip row)"
  else echo "  driver $2: 0 rows -> already taken / not eligible"; fi
}

{
echo "=== Part 1: drivers 601, 602, 603 press Accept on request 201 at the same moment ==="
barrier 1
for d in 601 602 603; do attempt 201 $d > $TMP/p1_$d.txt & done
wait
for d in 601 602 603; do show $TMP/p1_$d.txt $d 201; done
psql -X -d $DB -c "SELECT driver_id, to_char(released_at, 'HH24:MI:SS.US') AS released,
                          to_char(finished_at, 'HH24:MI:SS.US') AS finished, won
                   FROM race_log WHERE request_id = 201 ORDER BY finished_at"
psql -X -d $DB -c "SELECT r.request_id, r.status, t.trip_id, t.driver_id
                   FROM ride_requests r LEFT JOIN trips t USING (request_id) WHERE r.request_id = 201"

echo "=== Part 1b: driver 604 accepts request 203 and keeps the transaction open 2 s ==="
psql -X -q -d $DB -v request_id=203 -v driver_id=604 -v vehicle_id=604 > $TMP/p1b_604.txt 2>&1 <<'SQL' &
\pset tuples_only on
BEGIN;
\i critical/accept_ride.sql
SELECT pg_sleep(2);
COMMIT;
SQL
sleep 0.5
for d in 605 606; do
  psql -X -q -d $DB -v request_id=203 -v driver_id=$d -v vehicle_id=$d -c '\pset tuples_only on' \
       -f critical/accept_ride.sql > $TMP/p1b_$d.txt 2>&1 &
done
sleep 0.5
echo "-- while 604 holds the request row, the other two sessions wait:"
psql -X -d $DB -c "SELECT pid, wait_event_type, wait_event, state
                   FROM pg_stat_activity
                   WHERE datname = current_database() AND wait_event_type = 'Lock'"
wait
for d in 604 605 606; do show $TMP/p1b_$d.txt $d 203; done

echo
echo "=== Part 2: stress, 200 requests x 3 drivers released together (10 batches of 20) ==="
b=0
while [ $b -lt 10 ]; do
  barrier 1
  i=1
  while [ $i -le 20 ]; do
    r=$((b * 20 + i))
    for k in 0 1 2; do attempt $r $(( (r - 1) * 3 + k + 1 )) > /dev/null & done
    i=$((i + 1))
  done
  wait
  b=$((b + 1))
done
psql -X -d $DB <<'SQL'
SELECT count(*) FILTER (WHERE status = 'accepted') AS requests_accepted,
       (SELECT count(*) FROM trips WHERE request_id <= 200) AS trips_created,
       (SELECT count(*) FROM (SELECT request_id FROM trips GROUP BY 1 HAVING count(*) > 1) x)
           AS requests_with_2plus_trips,
       (SELECT count(*) FROM ride_requests r WHERE status = 'accepted'
           AND NOT EXISTS (SELECT 1 FROM trips t WHERE t.request_id = r.request_id))
           AS accepted_without_trip
FROM ride_requests WHERE request_id <= 200;
-- evidence that the 3 attempts per request really overlapped
WITH per_req AS (
    SELECT request_id,
           count(*) AS attempts,
           count(*) FILTER (WHERE won) AS winners,
           extract(epoch FROM max(released_at) - min(released_at)) * 1000 AS release_spread_ms,
           max(released_at) < min(finished_at) FILTER (WHERE won) AS all_started_before_winner_finished
    FROM race_log WHERE request_id <= 200 GROUP BY request_id)
SELECT count(*) AS requests,
       sum(attempts) AS attempts,
       count(*) FILTER (WHERE winners = 1) AS exactly_one_winner,
       round(percentile_cont(0.5) WITHIN GROUP (ORDER BY release_spread_ms)::numeric, 2) AS median_release_spread_ms,
       round(max(release_spread_ms)::numeric, 2) AS max_release_spread_ms,
       count(*) FILTER (WHERE all_started_before_winner_finished) AS requests_with_true_overlap
FROM per_req;
SQL

echo "=== Part 3: driver 607 taps Accept on requests 204, 205, 206 at the same moment ==="
barrier 1
for r in 204 205 206; do attempt $r 607 > $TMP/p3_$r.txt & done
wait
for r in 204 205 206; do
  if grep -q ERROR $TMP/p3_$r.txt; then echo "  request $r: ERROR $(grep -o 'violates[^"]*"[^"]*"' $TMP/p3_$r.txt | head -1)"
  elif grep -qE "\| +$r +\| +607 +\|" $TMP/p3_$r.txt; then echo "  request $r: WON"
  else echo "  request $r: 0 rows"; fi
done
psql -X -d $DB -c "SELECT r.request_id, r.status, t.driver_id
                   FROM ride_requests r LEFT JOIN trips t USING (request_id)
                   WHERE r.request_id IN (204, 205, 206) ORDER BY 1"
echo "-> one trip; the other two requests are still open for other drivers"

echo "=== Part 4: ops suspends the driver at the same moment the driver accepts ==="
suspend_during_accept() {  # $1 driver, $2 request, $3 statement file
  psql -X -q -d $DB > $TMP/p4_admin_$1.txt 2>&1 <<SQL &
BEGIN;
UPDATE drivers SET status = 'suspended' WHERE driver_id = $1;
SELECT pg_sleep(1.5);
COMMIT;
SQL
  sleep 0.4
  psql -X -q -d $DB -v request_id=$2 -v driver_id=$1 -v vehicle_id=$1 -c '\pset tuples_only on' \
       -f $3 > $TMP/p4_$1.txt 2>&1
  wait
  psql -X -At -d $DB -c "SELECT '  driver ' || d.driver_id || ' is now ' || d.status
                                || ', trips for request $2: ' || count(t.trip_id)
                         FROM drivers d LEFT JOIN trips t ON t.request_id = $2
                         WHERE d.driver_id = $1 GROUP BY d.driver_id, d.status"
}
echo "-- 4a: v1 statement (driver row not locked)"
suspend_during_accept 608 207 critical/accept_ride_v1.sql
echo "-- 4b: current statement (FOR SHARE on driver and vehicle)"
suspend_during_accept 609 208 critical/accept_ride.sql
echo "-> v1 gives a trip to a driver who is suspended at commit time; the current statement waits, re-checks, and refuses"

echo
echo "=== Part 5: BROKEN version for contrast: check status, then insert (no lock, no UNIQUE) ==="
psql -X -q -d $DB -c "CREATE TABLE trips_naive (request_id bigint, driver_id int, at timestamptz DEFAULT clock_timestamp())"
naive() {  # check-then-act: SELECT says open, the app inserts
  psql -X -q -d $DB <<SQL >/dev/null 2>&1
SELECT pg_advisory_lock_shared(42) \gset
SELECT status = 'open' AS is_open FROM ride_requests WHERE request_id = 202 \gset
\if :is_open
  SELECT pg_sleep(0.2);   -- app round trip between the check and the write
  INSERT INTO trips_naive (request_id, driver_id) VALUES (202, $1);
\endif
SQL
}
barrier 1
naive 601 & naive 602 & naive 603 &
wait
psql -X -d $DB -c "SELECT request_id, driver_id, to_char(at, 'HH24:MI:SS.US') AS at FROM trips_naive ORDER BY at"
echo "-> the broken version gives one request to 3 drivers"
} > $OUT 2>&1
cat $OUT
rm -rf $TMP
