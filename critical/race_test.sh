#!/bin/sh
# D4 test: three drivers press "Accept" on the same request at the same moment.
#   Part 1  deterministic, 3 real psql sessions released together by a barrier
#   Part 2  stress: 200 requests x 3 simultaneous drivers = 600 accept attempts
#   Part 3  the broken version (check, then insert, no lock), for contrast
# Usage: sh critical/race_test.sh   (from the repo root)  -> out/race_test.txt
set -e
cd "$(dirname "$0")/.."
DB=rideloop_d4
OUT=out/race_test.txt
mkdir -p out
dropdb --if-exists $DB 2>/dev/null; createdb $DB
psql -X -q -v ON_ERROR_STOP=1 -d $DB -f schema/schema.sql
psql -X -q -v ON_ERROR_STOP=1 -d $DB <<'SQL'
INSERT INTO districts (city_id, name, center_lat, center_lng) VALUES (1, 'Eixample', 41.3888, 2.1590);
INSERT INTO riders (full_name, email, phone, home_city_id)
SELECT 'Rider ' || i, 'r' || i || '@example.com', '+3460' || lpad(i::text, 7, '0'), 1
FROM generate_series(1, 203) i;
INSERT INTO drivers (full_name, email, phone, license_no, city_id, status)
SELECT 'Driver ' || i, 'd' || i || '@example.com', '+3470' || lpad(i::text, 7, '0'), 'L-' || i, 1, 'active'
FROM generate_series(1, 606) i;
INSERT INTO vehicles (driver_id, vehicle_type, plate, model, seats)           -- vehicle_id = driver_id
SELECT i, 'car', 'P-' || i, 'Seat Leon', 4 FROM generate_series(1, 606) i;
INSERT INTO ride_requests (rider_id, city_id, pickup_district_id, pickup_lat, pickup_lng,
                           dropoff_lat, dropoff_lng, vehicle_type)              -- request_id 1..203
SELECT i, 1, 1, 41.39, 2.16, 41.40, 2.17, 'car' FROM generate_series(1, 203) i;
SQL

# One attempt: wait at the barrier (shared advisory lock 42), then run the D4 statement.
attempt() {  # $1 request, $2 driver, $3 label
  psql -X -q -d $DB -v request_id=$1 -v driver_id=$2 -v vehicle_id=$2 <<SQL 2>&1
\pset tuples_only on
SELECT pg_advisory_lock_shared(42);
SELECT '$3 released at ' || to_char(clock_timestamp(), 'HH24:MI:SS.US');
\i critical/accept_ride.sql
SELECT '$3 finished at ' || to_char(clock_timestamp(), 'HH24:MI:SS.US');
SQL
}

{
echo "=== Part 1: request 201, drivers 601/602/603 press Accept together ==="
# The barrier holds the exclusive advisory lock; the three sessions queue behind it.
psql -X -q -d $DB -c "SELECT pg_advisory_lock(42), pg_sleep(2)" >/dev/null &
BARRIER=$!
sleep 0.5
attempt 201 601 "driver 601" > /tmp/rl_a1.txt &
attempt 201 602 "driver 602" > /tmp/rl_a2.txt &
attempt 201 603 "driver 603" > /tmp/rl_a3.txt &
wait
for f in /tmp/rl_a1.txt /tmp/rl_a2.txt /tmp/rl_a3.txt; do
  grep -v '^$' $f | grep -v 'pg_advisory' | sed 's/^ *//'
  if grep -q '| *201 |' $f; then echo "  -> WON: got 1 trip row"; else echo "  -> 0 rows: already taken"; fi
  echo
done
psql -X -d $DB -c "SELECT trip_id, request_id, driver_id FROM trips WHERE request_id = 201"
psql -X -d $DB -c "SELECT request_id, status FROM ride_requests WHERE request_id = 201"

echo "=== Part 1b: make the wait visible. Driver 604 accepts request 203 but keeps the transaction open 2 s ==="
psql -X -q -d $DB -v request_id=203 -v driver_id=604 -v vehicle_id=604 <<'SQL' > /tmp/rl_b1.txt 2>&1 &
\pset tuples_only on
BEGIN;
\i critical/accept_ride.sql
SELECT 'driver 604 holds the row lock until ' || to_char(clock_timestamp() + interval '2 s', 'HH24:MI:SS');
SELECT pg_sleep(2);
COMMIT;
SQL
sleep 0.5
T0=$(date +%s)
for d in 605 606; do
  psql -X -q -d $DB -v request_id=203 -v driver_id=$d -v vehicle_id=$d -c "\\pset tuples_only on" -f critical/accept_ride.sql > /tmp/rl_b$d.txt 2>&1 &
done
sleep 0.5
echo "-- while 604 holds the lock, the other two sessions are waiting:"
psql -X -d $DB -c "SELECT pid, wait_event_type, wait_event, state, left(regexp_replace(query, '\s+', ' ', 'g'), 45) AS query
                   FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'"
wait
echo "-- driver 604:"; grep -v '^$' /tmp/rl_b1.txt | sed 's/^ *//'
for d in 605 606; do
  if grep -q '| *203 |' /tmp/rl_b$d.txt; then echo "-- driver $d: WON (unexpected)"; else echo "-- driver $d: 0 rows after waiting ~$(( $(date +%s) - T0 )) s -> already taken"; fi
done
psql -X -d $DB -c "SELECT trip_id, request_id, driver_id FROM trips WHERE request_id = 203"

echo "=== Part 2: stress, 200 requests x 3 drivers released together (10 batches of 20) ==="
b=0
while [ $b -lt 10 ]; do
  psql -X -q -d $DB -c "SELECT pg_advisory_lock(42), pg_sleep(1)" >/dev/null &
  sleep 0.3
  i=1
  while [ $i -le 20 ]; do
    r=$((b * 20 + i))
    for k in 0 1 2; do
      attempt $r $(( (r - 1) * 3 + k + 1 )) "r$r" > /dev/null &
    done
    i=$((i + 1))
  done
  wait
  b=$((b + 1))
done
psql -X -d $DB <<'SQL'
SELECT count(*) AS requests_accepted,
       (SELECT count(*) FROM trips WHERE request_id <= 200) AS trips_created,
       (SELECT count(*) FROM (SELECT request_id FROM trips GROUP BY 1 HAVING count(*) > 1) x)
           AS requests_with_2plus_trips,
       (SELECT count(*) FROM ride_requests r WHERE status = 'accepted'
           AND NOT EXISTS (SELECT 1 FROM trips t WHERE t.request_id = r.request_id))
           AS accepted_without_trip
FROM ride_requests WHERE request_id <= 200 AND status = 'accepted';
SQL

echo "=== Part 3: BROKEN version for contrast: check status, then insert (no lock, no UNIQUE) ==="
psql -X -q -d $DB -c "CREATE TABLE trips_naive (request_id bigint, driver_id int, at timestamptz DEFAULT clock_timestamp())"   # uses open request 202
naive() {  # check-then-act: SELECT says open, app inserts
  psql -X -q -d $DB <<SQL >/dev/null 2>&1
SELECT pg_advisory_lock_shared(42);
SELECT status = 'open' AS is_open FROM ride_requests WHERE request_id = 202 \gset
\if :is_open
  SELECT pg_sleep(0.2);   -- app round trip between the check and the write
  INSERT INTO trips_naive (request_id, driver_id) VALUES (202, $1);
\endif
SQL
}
psql -X -q -d $DB -c "SELECT pg_advisory_lock(42), pg_sleep(1)" >/dev/null &
sleep 0.3
naive 601 & naive 602 & naive 603 &
wait
psql -X -d $DB -c "SELECT request_id, driver_id, at FROM trips_naive ORDER BY at"
echo "-> the broken version accepts one request for 3 drivers"
} > $OUT 2>&1
cat $OUT
