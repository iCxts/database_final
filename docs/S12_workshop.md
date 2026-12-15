# S12 workshop (Checkpoint 2): numbers, decisions, review

## Step 1: Numbers

| Number | Value | Assumption or source |
|---|---|---|
| Rows per day in the main event table | **24,000 trips** (30,000 requests) | D1: 30k requests/day (BCN 12k, SG 18k), 80% accepted |
| Peak writes per second | **≈ 5/s** transactional + **400/s** location UPSERTs (UNLOGGED) | Writes/day: requests insert 30k + status 30k + trips insert 24k + pickup 21.6k + complete/cancel 24k + ratings 13k ≈ **143k/day** = 1.65/s on average; peak hour ≈ 3×. Snapshot: 2,000 rows every 30 s. Pings: 2,000 drivers ÷ 5 s. |
| Peak reads/s of the hottest query | **240/s**: driver-position tracking (primary-key read). In Postgres, trip history (Q2) ~50/s. | 1,200 concurrent trips at peak, the rider app polls every 5 s; trip history: 40k monthly riders open it a few times a day, mostly in peaks |
| Size after one year | **~10 GB** without routes; **+~17 GB** of routes (JSONB) | requests 11.0M + trips 8.8M + ratings 4.7M ≈ 24.5M rows × 200 B × 2. Routes: 1 point / 15 s on an ~18-min trip ≈ 72 points ≈ 2 KB per trip × 8.8M. **If every ping were kept: 12.6B rows ≈ 5 TB/year** (why ADR-1 rejects it). |
| How fresh must reports be? | **≤ 1 h** (Q3–Q8); live position ≤ 5 s | Ops looks at the day; finance at day close |
| What if the DB is down for 10 minutes? | **Postgres:** no new accepts → ~600 requests lost at peak (1/s), about €8k of bookings at an average fare of €14. Trips already running finish; the app queues completion and rating writes and retries them (idempotent by `trip_id`). **Redis:** no outage. Pings go straight to the UNLOGGED Postgres table (measured 400/s at 1.2 ms). | Managed Postgres with a standby; failover ~1–2 min (RTO) |
| How long may the database be down? (RTO) | **≤ 2 min per incident** (automatic failover); **max 43 min/month** (99.9%); a single outage over **10 min** is a serious incident | Peak cost ≈ 60 requests/min × 80% accepted × €14 ≈ **€670 per minute**; average ≈ €235/min. After a failover the UNLOGGED location table is empty: matching is blind for ~5 s until the next pings |
| How much data can we lose in a crash (RPO)? | **Trips, fares, ratings: 0 committed transactions** (synchronous standby). **Positions: ~5 s**, because drivers resend; the snapshot table is emptied on crash and refilled within 30 s. | Money and the D4 rule must survive; positions are throwaway |

## Step 2: Decisions we made

| # | Decision | Where |
|---|---|---|
| 1 | **Latest positions in one UNLOGGED Postgres table; Redis rejected after measuring** | **ADR-1** |
| 2 | **Accept = one conditional UPDATE → INSERT at READ COMMITTED; UNIQUE as backstop** | **ADR-2**, D4 |
| 3 | No PostGIS: built-in `point` + GiST KNN + haversine (`schema.sql` must run without superuser) | D2, D6 #1 |
| 4 | Routes stored as JSONB on the trip, not a points table (~1.9M rows/day avoided) | D2 note |
| 5 | Retention: trips/fares/ratings 5 years; routes 1 year (then set to NULL); off-trip pings never stored. Partition `trips` by month once it passes ~50M rows (~5 years). | D1 |
| 6 | Cache: only driver positions (≤ 5 s). No query cache. Q3–Q8 run on a read replica (≤ 1 h freshness is fine); a materialised view is refreshed hourly if they get slow. | D3 |
| 7 | Analytics stay in Postgres (no DuckDB yet): ~10 GB/year fits one instance | Revisit when reports take > 10 s, or with location-history analytics |
| 8 | Managed Postgres (multi-AZ, sync standby), not self-hosted: a student team cannot run failover itself | — |
| 9 | Deployment: one database for both cities in this project; `city_id` is the natural shard key. In production, Singapore → EU round trips (~170 ms) break the 100 ms accept target, so we would deploy one stack per region. | D1 latency target |
| 10 | Rules live in the database (FKs, CHECKs, triggers), not only in the app | D2, 34 tests |

ADR-1 = decision 1, the twist. ADR-2 = decision 2, the critical write.

## Step 3: ADR → [`D5_ADR.md`](D5_ADR.md)

## Step 4: AI sparring and review checklist

### AI objections
A fresh AI with no project context, prompted as "senior engineer, three strongest objections". Full detail: D6 log entry 9.

| # | Objection | Applies to our numbers? | What we did |
|---|---|---|---|
| 1 | The "isolation" argument for Redis was never measured | **Yes.** We measured it, and it is wrong at our scale: accept p99 55.8 → 27.6 ms with the full ping and tracking load (no degradation) | **ADR-1 changed to Postgres only (UNLOGGED)** |
| 2 | Nobody owns the "available" state; TTL 15 s > 5 s freshness | **Yes** | Gone with Redis: one table owns the state |
| 3 | Driver row not locked; untested cases; no proof of overlap | **Yes, a real bug** (Part 4a) | `FOR SHARE` fix + 2 new tests + overlap evidence (149/200) |

### Self-review against the checklist

| # | Check | ✓ / ✗ / note |
|---|---|---|
| 1 | Context has real numbers | ✓ 400 writes/s, 240 reads/s, 34.6M pings/day, ≤ 5 s, 5 TB/year if kept |
| 2 | At least two options, one "Postgres only" | ✓ Two Postgres-only options (logged, UNLOGGED) + Redis |
| 3 | Honest pros **and** cons per option | ✓ We admit Postgres has 100× capacity headroom |
| 4 | Decision follows from numbers, not popularity | ✓ Redis was dropped because the measured isolation benefit was zero; UNLOGGED fixes the measured WAL cost |
| 5 | Consequences include operations | ✓ Monitoring list, failure modes, managed services. ✓ No backup for the location table, on purpose; alerts listed |
| 6 | At least one downside admitted | ✓ Empty after a crash, load on the primary, no replicas for tracking |
| 7 | Revisit trigger named | ✓ > 10k online drivers, replicas needed, accept p99 rises |
| 8 | Understandable in 3 minutes | Check with the other team |

## Remaining before Thursday 17:00

| Item | Status |
|---|---|
| D1, D2 | ✅ Done (Checkpoint 1) |
| D4 race test | ✅ `critical/race_test.sh` → `out/race_test.txt` (5 parts, including suspension and 1-driver × N) |
| D5 ADR | Draft ✅; apply review feedback |
| D3 seed generator (6 months, ~120k trips) | ✅ `data/gen_seed.py`: 160k requests, 128,673 trips, loads in 5 s |
| D3 8 queries + cross-checks + results | ⏳ After the seed. Q1 must refresh the snapshot first (60 s freshness). |
| D3 EXPLAIN before/after (Q1, Q2) + `indexes.sql` | ⏳ Q1 is already measured: GiST KNN 0.5 ms |
| Redis | Dropped (ADR-1); the container stays only for the benchmark |
| D6 ≥ 5 entries | ✅ 9 entries |
| D7 slides (≤ 12) | ⏳ |
| PDF build | ⏳ |
