# RideLoop — design spec

Working spec agreed on 14 Dec 2026. Deliverables refine it; if they disagree, the deliverable wins. Authoritative versions: `schema/schema.sql` and `docs/D1_requirements.md`, `docs/D2_normal_form.md`.

## Constraints

- `schema.sql` must run on an **empty PostgreSQL 14** database: −10 points if it fails.
  - **No extensions.** `earthdistance` is not a trusted extension on PG14, so it needs superuser (see D6 entry 1).
  - Geo uses the built-in `point` type: a GiST index and KNN `<->` find candidates, and SQL haversine reorders them exactly.
  - Performance indexes live in `queries/indexes.sql`, separate from the schema, so the "before" EXPLAIN plans are real.
- Live location pings (~2,000 drivers × 1 per 5 s ≈ **400 writes/s**) go to **Redis**, run in Docker.

## Schema (overview)

### Reference tables

| Table | Key columns |
|---|---|
| `currencies` | EUR, SGD (FK target) |
| `cities` | `currency` → `currencies`, `timezone` (IANA, validated by CHECK) |
| `districts` | unique per city |
| `fx_rates` | `(rate_date, currency)` → `eur_per_unit`; EUR = 1 |
| `cancel_reasons` | `code`, `cancelled_by` ∈ {rider, driver, system} |

### People and vehicles

| Table | Notes |
|---|---|
| `riders` | |
| `drivers` | home city, account status |
| `vehicles` | `vehicle_type` ∈ {scooter, car}, `plate` UNIQUE |

### `ride_requests`

- **Columns:** rider, city, `pickup_district_id`, pickup and dropoff lat/lng, vehicle type, `requested_at timestamptz`.
- **Status:** `status` ∈ {open, accepted, cancelled, expired}.
- **CHECKs:** tie the status to its timestamps.
- **District:** stored, not computed. Without PostGIS there is no point-in-polygon lookup. This is a deliberate denormalisation, documented in D2.

### `trips` (main event table)

- **Request link:** `request_id` UNIQUE.
- **Columns:** driver, vehicle.
- **Status:** `status` ∈ {accepted, in_progress, completed, cancelled}.
- **Timestamps:** `accepted_at`, `picked_up_at`, `completed_at`, `cancelled_at`.
- **Fare and metrics:** `fare_local numeric(10,2)`, `distance_m`. Duration is derived from the timestamps, not stored.
- **Type copy:** `vehicle_type` is copied from the request, so composite FKs can prove the vehicle matches the type.
- **Cancellation:** `cancel_reason_code` is required if and only if the trip is cancelled (CHECK).
- **Route:** `route jsonb`, the downsampled on-trip points.
- **Indexes:** a partial unique index on `(driver_id) WHERE status IN ('accepted','in_progress')`. A driver can never hold two active trips.

### Other tables

- **`trip_ratings`:** `trip_id` PK, `score` 1–5.
- **`driver_last_location`:** one row per driver with `pos point`, `is_online`, `is_available` and `updated_at`.
  - Redis flushes it every ~30 s.
  - It has a GiST index on `pos`.
  - Q1 is answered from this table in SQL. Redis `GEOSEARCH` is the hot path.

## The 8 questions (definitions)

| # | Question | Definition |
|---|---|---|
| Q1 | Nearest available drivers to a point | Online and available, `updated_at` ≤ 60 s old. KNN candidates, then haversine distance, top N. |
| Q2 | A rider's trip history | Requests and trips for one rider, newest first. |
| Q3 | Trips and revenue per city per day | Completed trips. Day = `completed_at AT TIME ZONE city.timezone`. Local currency, and EUR via `fx_rates` for that day. |
| Q4 | Average pickup time per district | `picked_up_at − accepted_at`, completed trips only, grouped by pickup district. |
| Q5 | Drivers with rating < 4.2 and > 50 trips | Average score < 4.2 **and** > 50 completed trips. |
| Q6 | Peak hours per city | Request count by local hour (`requested_at AT TIME ZONE tz`). |
| Q7 | Cancelled-trip rate by reason | Cancelled trips with that reason ÷ all accepted trips, per city. Covers rider, driver and system cancellations **after acceptance**; requests cancelled before acceptance have no trip and no reason. |
| Q8 | Repeat riders per month | Riders with ≥ 2 completed trips in the same local calendar month. |

Each query has a **cross-check query**. Results are captured in `out/`.

## D4: the critical write

```sql
WITH claim AS (
  UPDATE ride_requests SET status = 'accepted'
  WHERE request_id = $1 AND status = 'open'
  RETURNING request_id)
INSERT INTO trips (request_id, driver_id, ...)
SELECT request_id, $2, ... FROM claim
RETURNING trip_id;
```

- **Row lock:** under READ COMMITTED, the row lock serialises the three drivers.
- **Losers:** the two that lose re-check `status = 'open'` and get 0 rows.
- **Backstops:** `UNIQUE(request_id)` on `trips`, and the partial unique index on the driver.
- **Test:** three psql sessions start at the same moment. The output is captured in `out/race_test.txt`.

## D5: architecture

- **Redis GEO:**
  - one GEO set per city, holding **available** drivers;
  - a heartbeat key per driver with a 15 s TTL, because GEO members cannot expire individually;
  - a sweeper that removes stale members.
- **Postgres** holds:
  - trips;
  - the accept transaction;
  - a last-position snapshot every 30 s;
  - the on-trip route as JSONB.
- **Off-trip pings are not stored.**
- **Options compared:**
  1. Postgres only.
  2. Redis + Postgres. **Chosen.**
  3. Postgres + DuckDB for analytics.

## Seed data

- **Generator:** Python with a fixed random seed.
- **Volume:**
  - about 150k requests and 120k trips over 6 months;
  - 400 drivers and 5k riders.
- **Realism:**
  - a peak-hour profile per city;
  - skewed driver quality, so Q5 returns rows;
  - weighted cancellation reasons.
- **Acceptance check:** all 8 queries return non-empty, plausible results.
