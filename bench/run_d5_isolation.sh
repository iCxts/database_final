#!/bin/sh
# Reviewer objection 1: does ping + tracking traffic on the primary hurt the accept path?
# Accept workload = migrations/lab/old_app.pgbench (request + D4 accept + cancel), 20/s.
# Run A: accept alone. Run B: accept + 400 pings/s (UNLOGGED upserts) + 240 tracking reads/s.
# ORDER=BA runs B first (to rule out warm-up favouring the second run).
set -e
cd "$(dirname "$0")"
DB=${DB:-rideloop_mig}; OUT=../out/d5_isolation.txt; T=60
[ "${ORDER:-AB}" = AB ] && : > $OUT
LOGDIR=$(mktemp -d)
pct() { python3 -I - "$@" <<'PY'
import sys, glob
lat = []
for f in glob.glob(sys.argv[1] + "*"):
    for line in open(f):
        p = line.split()
        if len(p) > 2: lat.append(int(p[2]) / 1000)   # microseconds -> ms
lat.sort()
q = lambda x: lat[min(len(lat) - 1, int(x * len(lat)))]
print(f"n={len(lat)}  p50={q(.5):.2f} ms  p95={q(.95):.2f} ms  p99={q(.99):.2f} ms  max={lat[-1]:.2f} ms")
PY
}
sed 's/driver_last_location/dll_unlogged/' d5_pg_ping.pgbench > $LOGDIR/ping.pgbench
psql -X -q -d $DB -c "VACUUM ANALYZE trips; VACUUM ANALYZE ride_requests;" 2>/dev/null || true
run_a() {
echo "=== A: accept path alone (20/s, ${T}s) ==="
(cd $LOGDIR && pgbench -n -c 2 -R 20 -T $T -l --log-prefix=a -f "$OLDPWD/../migrations/lab/old_app.pgbench" $DB >/dev/null 2>&1)
pct $LOGDIR/a
}
run_b() {
echo "=== B: accept (20/s) + pings 400/s + tracking reads 240/s, same ${T}s ==="
(cd $LOGDIR && pgbench -n -c 4 -j 2 -R 400 -T $T -f ping.pgbench $DB > p.txt 2>&1 &
 cd $LOGDIR && pgbench -n -c 4 -j 2 -R 240 -T $T -f "$OLDPWD/d5_track_read.pgbench" $DB > r.txt 2>&1 &
 sleep 1; cd $LOGDIR && pgbench -n -c 2 -R 20 -T $((T-2)) -l --log-prefix=b -f "$OLDPWD/../migrations/lab/old_app.pgbench" $DB >/dev/null 2>&1; wait)
pct $LOGDIR/b
echo "background load achieved:"; grep -h "^tps" $LOGDIR/p.txt $LOGDIR/r.txt
}
{ echo "order: ${ORDER:-AB}"
  if [ "${ORDER:-AB}" = BA ]; then run_b; run_a; else run_a; run_b; fi
} | tee -a $OUT
