# RideLoop — scooter & car ride sharing (Final Project, Case 2)

Database design for ride sharing in **Barcelona** (EUR, `Europe/Madrid`) and **Singapore** (SGD, `Asia/Singapore`).
Target: **PostgreSQL 14, no extensions required** + **Redis** (Docker) for live driver locations.

## Deliverables

| # | Deliverable | Where |
|---|---|---|
| D1 | Requirements (1–2 pages) | `docs/D1_requirements.md` |
| D2 | Schema: DBML + screenshot, `schema.sql`, normal-form note | `schema/rideloop.dbml`, `schema/erd.png`, `schema/schema.sql`, `docs/D2_normal_form.md` |
| D3 | Data + 8 queries + EXPLAIN before/after | `data/gen_seed.py` → `data/seed.sql`, `queries/queries.sql`, `queries/indexes.sql`, `out/` |
| D4 | Critical write: one request accepted by exactly one driver | `critical/accept_ride.sql`, `critical/race_test.sh`, `out/race_test.txt` |
| D5 | Architecture Decision Record | `docs/D5_ADR.md`, `redis/` |
| D6 | AI log (≥ 5 entries) | `docs/D6_ai_log.md` |
| D7 | Slides (max 12) | `slides/` |

Design spec: [`docs/design.md`](docs/design.md)

## Deliverables brief

### D1: Requirements (≤ 2 pages) · 10 pts
- **Users:**
  - Rider: request, cancel, track, pay, rate 1–5, see history.
  - Driver: online/offline, location every 5 s, accept, pick up, complete, cancel.
  - Ops / city manager, Finance.
  - System: expires requests, no-show cancels.
- **Data:** cities (currency, timezone), districts, riders, drivers, vehicles, ride requests, trips, ratings, cancel reasons, daily FX rates, each driver's last location.
- **Numbers:**

  | Metric | Value |
  |---|---|
  | Registered drivers / riders | 4,000 / 200,000 |
  | Peak online drivers | 2,000 |
  | Location pings | **400 writes/s** (34.6M/day) |
  | Ride requests | 30k/day |
  | Trips | ~24k/day |
  | Concurrent active trips at peak | ~1,200 |
  | Driver-position polling at peak | ~240 reads/s |

- **Freshness:** live position ≤ 5 s; Postgres snapshot ≤ 30 s; analytics hourly or daily.
- **Retention:** trips 5 years; routes 1 year; off-trip pings 0 days.
- **Must never happen:**
  - a request accepted by 2 drivers;
  - a driver with 2 active trips;
  - a rating outside 1–5 or from someone not on the trip;
  - a completed trip without a fare;
  - revenue counted on the wrong local day or in the wrong currency.

### D2: Schema · 20 pts (−10 if it doesn't run)
- **Files:** `rideloop.dbml` + `erd.png` (local render for now; swap in the dbdiagram.io screenshot); `schema.sql` runs on empty PG14, **no extensions**. `sh schema/test_schema.sh` loads it into a fresh DB and runs **34 constraint tests** (`out/constraint_tests.txt`).
- **Tables:** `currencies`, `cities`, `districts`, `fx_rates`, `cancel_reasons`, `riders`, `drivers`, `vehicles`, `ride_requests`, `trips`, `trip_ratings`, `driver_last_location`.
- **Key rules:**
  - `trips.request_id UNIQUE`.
  - Partial unique index: a driver has ≤ 1 active trip.
  - CHECKs tie status to timestamps and fare.
  - Timestamps in order.
  - Cancel reason iff cancelled.
  - Score 1–5.
  - Composite FKs: district in the request's city; vehicle belongs to the driver and matches the requested type.
  - Triggers: status only moves forward; a trip only for an accepted request; a rating only for a completed trip.
- **Normal form:** 3NF except `ride_requests` (city_id is derivable from the district). Deliberate redundancy, each one guarded by a constraint:
  - `ride_requests.city_id`, guarded by a composite FK;
  - `trips.vehicle_type` copied from the request (a cross-table copy, guarded by composite FKs);
  - request `status='accepted'` (the row D4 locks);
  - stored `pickup_district_id` (no PostGIS polygons);
  - `route jsonb` (always read whole);
  - `driver_last_location` (a cache of Redis).
- The driver's average rating, trip duration and EUR fare are computed, not stored. Details: `docs/D2_normal_form.md`.

### D3: Data and queries · 15 + 10 pts
- **Seed:** `data/gen_seed.py` with a fixed random seed.
  - **Volume:** 6 months, ~150k requests, ~120k trips, 400 drivers, 5k riders.
  - **Shape:** realistic peaks, skewed driver quality, weighted cancel reasons.
- **`queries/queries.sql`:** the 8 questions below, each with a **cross-check query**; results go to `out/`.
- **Performance:** `queries/indexes.sql`, with EXPLAIN ANALYZE before and after for **Q1** (GiST KNN on `pos`) and **Q2** (`(rider_id, requested_at DESC)`).
- **Trade-offs:**
  - Indexes cost write speed.
  - GiST blocks HOT updates.
  - Analytics queries need materialised views or DuckDB, not more indexes.

### D4: Critical write · 10 pts
- **Rule:** one request is accepted by **exactly one driver**, even if 3 press Accept at once.
- **How:** a single statement. A CTE runs `UPDATE ride_requests ... WHERE status='open' RETURNING` and then `INSERT INTO trips`. Under READ COMMITTED the row lock makes the losers get 0 rows.
- **Backstops:** `UNIQUE(request_id)`, plus the active-trip partial index.
- **Test (`critical/race_test.sh`):**
  1. A deterministic 3-session demo: A holds the lock, B and C block, then get 0 rows.
  2. A stress run with 3 × 200 parallel accepts; the duplicates check must return 0 rows.
  3. The broken SELECT-then-INSERT version, for contrast.

### D5: Architecture Decision Record (1–2 pages) · 15 pts
**ADR-1:** "Live driver locations in Redis GEO, trips in Postgres."

**Context:** 400 writes/s, ≤ 5 s freshness, only the latest point matters.

**Options:**
1. Postgres only (UPSERT churn, dead tuples, WAL).
2. **Redis GEO + Postgres.** Chosen.
3. Postgres + DuckDB (analytics only).

**Redis design:**
- one GEO set per city, holding available drivers;
- a 15 s heartbeat key per driver (GEO members can't have their own TTL);
- a sweeper;
- a flush to Postgres every 30 s.

**Consequences:**
- Two stores; the snapshot can be up to 30 s stale.
- Losing Redis loses only ephemeral data.
- Revisit at more than 50k drivers, or if we need location-history analytics.

Demo in `redis/`.

### D6: AI log (≥ 5 entries) · 5 pts
- Each entry: prompt, what was wrong, how we checked it.
- Already logged:
  - `earthdistance` needs superuser;
  - Redis GEO members can't have their own TTL.

### D7: Slides (max 12)
Every member speaks.

| Part | Time |
|---|---|
| Case and numbers | 2 min |
| ERD, constraints, denormalisations | 4 min |
| Live query demo + EXPLAIN | 3 min |
| Critical write + live 3-session race | 3 min |
| ADR | 3 min |

### The 8 questions
| # | Question | Definition |
|---|---|---|
| Q1 | Nearest available drivers to a point | Online, available, seen in the last 60 s; KNN then haversine |
| Q2 | A rider's trip history | Newest first |
| Q3 | Trips and revenue per city per day | Local day; local currency + EUR via daily `fx_rates` |
| Q4 | Average pickup time per district | `picked_up_at − accepted_at`, completed trips |
| Q5 | Drivers with rating < 4.2 and > 50 trips | Average score < 4.2 and > 50 completed trips |
| Q6 | Peak hours per city | Request count by local hour |
| Q7 | Cancelled-trip rate by reason | Cancelled trips with that reason ÷ all accepted trips, per city (post-accept cancellations only) |
| Q8 | Repeat riders per month | ≥ 2 completed trips in the same local month |

## Run it (empty database)

```sh
sh schema/test_schema.sh                         # D2: fresh DB + 34 constraint tests
createdb rideloop
psql -v ON_ERROR_STOP=1 -d rideloop -f schema/schema.sql
gunzip -c data/seed.sql.gz | psql -v ON_ERROR_STOP=1 -d rideloop   # or: python3 data/gen_seed.py && psql ... -f data/seed.sql
psql -d rideloop -f queries/queries.sql          # before indexes
psql -v ON_ERROR_STOP=1 -d rideloop -f queries/indexes.sql
psql -d rideloop -f queries/queries.sql          # after indexes
sh critical/race_test.sh                         # D4 concurrency test
```

## Timeline

| When | What |
|---|---|
| Mon 14 Dec | Checkpoint 1: D1 + D2 |
| Tue 15 Dec | Checkpoint 2: D5 draft, queries in progress |
| Thu 17 Dec 17:00 | Submit everything |
| Fri 18 Dec | Defence (15 min + Q&A) |
