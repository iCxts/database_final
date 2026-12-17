# RideLoop — scooter & car ride sharing (Final Project, Case 2)

Database design for ride sharing in **Barcelona** (EUR, `Europe/Madrid`) and **Singapore** (SGD, `Asia/Singapore`).
Target: **PostgreSQL 14, no extensions required.** Live driver locations are one UNLOGGED row per driver. Redis was considered and rejected after measuring (D5).

## Deliverables

| # | Deliverable | Where |
|---|---|---|
| D1 | Requirements (1–2 pages) | `docs/D1_requirements.md` |
| D2 | Schema: DBML + screenshot, `schema.sql`, normal-form note | `schema/rideloop.dbml`, `schema/erd_dbdiagram.png` (dbdiagram.io export, cropped to the 12 RideLoop tables), `schema/schema.sql`, `docs/D2_normal_form.md` |
| D3 | Data + 8 queries + EXPLAIN before/after | `data/gen_seed.py` → `data/seed.sql.gz`, `queries/queries.sql`, `queries/indexes.sql`, `queries/q1_index_demo.sql`, `out/d3_*.txt` |
| D4 | Critical write: one request accepted by exactly one driver | `critical/accept_ride.sql`, `critical/race_test.sh`, `out/race_test.txt` |
| D5 | Architecture Decision Records | `docs/D5_ADR.md`, `bench/` (measurements), `docs/S12_workshop.md` |
| D6 | AI log (≥ 5 entries) | `docs/D6_ai_log.md` (12 entries) |
| D7 | Slides (max 12) | `slides/deck.html` → `slides/RideLoop_D7_slides.pdf` (12 slides) |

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

- **Freshness:** live position ≤ 5 s; analytics hourly or daily.
- **Retention:** trips 5 years; routes 1 year; off-trip pings 0 days.
- **Downtime:** 99.9% = max 43 min/month; RTO ≤ 2 min (standby failover); RPO 0 for trips and fares; ≈ €670 lost per minute down at peak.
- **Must never happen:**
  - a request accepted by 2 drivers;
  - a driver with 2 active trips;
  - a rating outside 1–5 or from someone not on the trip;
  - a completed trip without a fare;
  - revenue counted on the wrong local day or in the wrong currency.

### D2: Schema · 20 pts (−10 if it doesn't run)
- **Files:** `rideloop.dbml` + `erd_dbdiagram.png` (dbdiagram.io export, 12 tables); `schema.sql` runs on empty PG14, **no extensions**. `sh schema/test_schema.sh` loads it into a fresh DB and runs **34 constraint tests** (`out/constraint_tests.txt`).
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
  - `driver_last_location` (throwaway latest position, UNLOGGED).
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
- **How (`critical/accept_ride.sql`):** one statement at READ COMMITTED:
  - lock the driver and vehicle rows `FOR SHARE`;
  - `UPDATE ride_requests … WHERE status='open' RETURNING`;
  - `INSERT INTO trips`.
  The row lock makes the losers re-check and get 0 rows.
- **Backstops:** `UNIQUE(request_id)`, plus the active-trip partial index.
- **Test (`critical/race_test.sh` → `out/race_test.txt`):**
  1. 3 drivers on 1 request, including a variant where the wait is visible in `pg_stat_activity`;
  2. 200 requests × 3 drivers, with timing proof of overlap;
  3. 1 driver × 3 requests;
  4. a suspension during accept (the v1 bug vs the fix);
  5. the broken check-then-insert version.

### D5: Architecture Decision Records (1–2 pages) · 15 pts
- **ADR-1:** latest driver positions in **one UNLOGGED Postgres table, no Redis**.
  - Measured: 400 pings/s is about 1% of Postgres capacity.
  - The ping and tracking load does not slow the accept path.
  - UNLOGGED cuts WAL per ping by more than 10×.
  - Redis is the named revisit trigger.
- **ADR-2:** accept = one conditional UPDATE, not SELECT FOR UPDATE or SERIALIZABLE.
- **Evidence:** `bench/`, with results in `out/d5_*.txt`. The S12 workshop sheet is `docs/S12_workshop.md`.

### D6: AI log (≥ 5 entries) · 5 pts
- Each entry: prompt, what was wrong, how we checked it.
- Entries (12 in total, see `docs/D6_ai_log.md`); the four headline examples:
  - `earthdistance` needs superuser;
  - tests that passed for the wrong reason;
  - an AI migration's false "HOT" claim;
  - a real D4 race bug found by AI review.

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
psql -X -d rideloop -f data/refresh_locations.sql   # live positions "as of now" (Q1 needs them)
psql -X -d rideloop -f queries/queries.sql          # before indexes (Q1 uses the same 60 s window)
psql -X -d rideloop -f queries/indexes.sql          # D3 performance indexes
psql -X -d rideloop -f data/refresh_locations.sql
psql -X -d rideloop -f queries/queries.sql          # after indexes
psql -X -d rideloop -f queries/q1_index_demo.sql    # optional: Q1 with the GiST index forced (demo only)
sh critical/race_test.sh                         # D4 concurrency test
psql -X -v ON_ERROR_STOP=1 -d rideloop -f security/access.sql   # roles, column grants, RLS (undo: security/drop_access.sql)
psql -X -d rideloop -f security/test_access.sql     # 46 access tests, all run under SET ROLE
```

Q1 only sees drivers pinged in the last 60 seconds, so run `refresh_locations.sql` right before the query file. Each question's cross-check prints `ok = t` when the query and its independent recomputation agree.

## Who can see what (access control)

`security/access.sql` sits on top of the schema as a separate layer. Roles are server-wide, so this is kept out of `schema.sql`, which must run on an empty database again and again. Tests: `security/test_access.sql` → `out/access_tests.txt` (**46 PASS, 0 FAIL**).

| Role | Rows it sees | Columns hidden | Writes |
|---|---|---|---|
| `rideloop_rider_app` | own requests, trips, ratings; the driver of own trips; driver position only during an active trip | driver email/phone/licence | book a ride, cancel own **open** request, rate |
| `rideloop_driver_app` | own row and vehicles, own trips, **open** requests in own city | rider email/phone | own location ping, trip progress; accepting a ride **only** via `accept_ride()` |
| `rideloop_ops_bcn` / `_sg` | everything in **its city** (via `staff_city`) | none (ops has to call people) | `drivers.status` only (suspend) |
| `rideloop_analyst` | all rows, both cities | names, email, phone, licence, plate, exact GPS, routes, rating comments | none (and read-only by default) |

How it is enforced:
- **Column grants** decide which tables and columns a role may touch. They are an allow-list: nothing is granted to start with, so `SELECT *` fails.
- **Row-level security** decides which rows, and the default is deny: without `rideloop.rider_id`, the rider sees 0 rows. RLS is turned on for **every** table with personal data, so a child table cannot leak what its parent hides.
- **`accept_ride()`** is the D4 statement inside a `SECURITY DEFINER` function, with a fixed `search_path` and EXECUTE granted only to drivers. The driver id comes from the session, not from a parameter.
- **Hardening:**
  - no CONNECT/TEMP for PUBLIC;
  - no CREATE in `public`;
  - every role is NOLOGIN, so there are no passwords in the repo.
- **Limits:**
  - The app sets `rideloop.rider_id`, and anyone holding the role can change it. So this protects against app bugs, not against someone with a raw SQL shell on that role. The fix is a signed token checked in the database, or one login role per user.
  - The owner and superusers bypass RLS. That is why the seed, D3 and D4 still work unchanged, and why the app must never connect as the owner.
  - A driver can still type their own fare.

## Timeline

| When | What |
|---|---|
| Mon 14 Dec | Checkpoint 1: D1 + D2 |
| Tue 15 Dec | Checkpoint 2: D5 draft, queries in progress |
| Thu 17 Dec 17:00 | Submit everything |
| Fri 18 Dec | Defence (15 min + Q&A) |
