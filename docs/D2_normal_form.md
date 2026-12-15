# D2: Normal form and deliberate denormalisation

**Short answer:** every table is in **3NF** except `ride_requests`, which has one deliberate transitive dependency. On top of that there is some **controlled cross-table redundancy**: a fact stored in two tables. Each case exists so that a constraint can enforce a business rule, or because there is no PostGIS. Wherever two copies of a fact exist, a constraint keeps them consistent, so the update anomaly that normalisation prevents cannot happen.

## Functional dependencies per table (keys in bold)

| Table | Dependencies | NF |
|---|---|---|
| `currencies` | **code** → name | 3NF |
| `cities` | **city_id** → name, country_code, currency, timezone; name → city_id (candidate key) | 3NF |
| `districts` | **district_id** → city_id, name, center; (city_id, name) → district_id | 3NF |
| `fx_rates` | **(rate_date, currency)** → eur_per_unit | 3NF |
| `cancel_reasons` | **code** → description, cancelled_by | 3NF |
| `riders`, `drivers` | **id** → all; phone, lower(email), license_no are candidate keys | 3NF |
| `vehicles` | **vehicle_id** → driver_id, type, plate, model, seats; plate is a candidate key | 3NF |
| `ride_requests` | **request_id** → all; **pickup_district_id → city_id** | 2NF (deviation 1) |
| `trips` | **trip_id** → all; request_id → all (request_id is a candidate key, UNIQUE) | 3NF: `request_id → vehicle_type` is a dependency on a key, so it is not transitive. The copy is redundant *across* tables (deviation 2). |
| `trip_ratings` | **trip_id** → score, comment, rated_at | 3NF |
| `driver_last_location` | **driver_id** → pos, is_online, is_available, updated_at | 3NF (a cache, see 4) |

## Deliberate deviations

1. **`ride_requests.city_id` is also derivable from `pickup_district_id`.**
   - This is a transitive dependency.
   - We keep it because `city_id` is the grouping key for Q3 and Q6 and the partition key we would use later.
   - The composite FK `(pickup_district_id, city_id) → districts(district_id, city_id)` makes a mismatch impossible (constraint test 11).

2. **`trips.vehicle_type` is copied from the request.**
   - This is **not** a 3NF violation inside `trips`, because `request_id` is a candidate key there.
   - It is redundancy *between* tables: the same fact sits in `ride_requests` and in `trips`.
   - We keep it because it lets two composite FKs prove that the vehicle matches the requested type: `(request_id, vehicle_type) → ride_requests` and `(vehicle_id, driver_id, vehicle_type) → vehicles`.
   - Without the copy, this rule would need a trigger.
   - The copy cannot drift. The FK blocks any change to the request's type while a trip references it (constraint tests 19 and 20).

3. **`ride_requests.status = 'accepted'` duplicates "a trip row exists".**
   - We keep it because it is the row that the critical write (D4) locks and checks with `UPDATE ... WHERE status = 'open'`.
   - A trigger rejects a trip for a request that is not `accepted` (test 16).
   - The D4 statement sets the status and inserts the trip atomically.

4. **`pickup_district_id` is stored rather than computed from the coordinates.**
   - In reality the district is a function of (lat, lng) and the district polygons.
   - Without PostGIS (`schema.sql` must run on plain PG14) there is no point-in-polygon lookup, so the app geocodes once at request time.
   - Q4 groups by it.

**Also not strictly 1NF:** `trips.route jsonb` is an array of downsampled points. It is always read and written as a whole and never filtered point by point. A `trip_route_points` table would add ~1.9M rows/day: 24k trips × ~80 points. See D5.

`driver_last_location` is a **cache** of Redis (D5), not a source of truth, so staleness of up to 30 s is accepted by design. It is an **`UNLOGGED`** table: no WAL (measured 520 → 39 bytes per upsert), not replicated, and emptied after a crash. D5 ADR-1 explains why.

## What we deliberately did **not** denormalise

| Value | Where it comes from instead | Why |
|---|---|---|
| Driver average rating | `avg(score)` at query time (Q5) | It would need updating on every rating; Q5 is a daily report |
| Trip duration | `completed_at − picked_up_at` | Derived, so it could drift |
| Fare in EUR | `fare_local × fx_rates.eur_per_unit` for the local day | The rate is a fact of the day, not of the trip |
| Trip city and currency | trip → request → city → currency | One join |
| Rater of a rating | Always the trip's rider | With no column, "rated by someone not on the trip" cannot be stored |

## Rules enforced in the database (34 tests in `schema/constraint_tests.sql`, output in `out/constraint_tests.txt`)

| Mechanism | Rules |
|---|---|
| PK / UNIQUE | One trip per request; one rating per trip; one FX rate per currency per day; unique plate, phone, licence and case-insensitive email |
| Partial UNIQUE | A driver has at most one trip in `accepted` or `in_progress` |
| Composite FK | District is in the request's city; vehicle belongs to the driver; vehicle type matches the request |
| CHECK | Status ↔ required timestamps, fare and distance; timestamps in order; cancel reason iff cancelled; score 1–5; coordinate ranges; scooter = 1 seat; EUR rate = 1; valid IANA timezone; available ⇒ online |
| Trigger | Status transitions only move forward; a trip only for an accepted request; a rating only for a completed trip, after completion |

## Known gaps (enforced in the D4 accept statement, not by the schema)

- The driver's `status` must be `active`, and the vehicle must be `is_active`.
- The driver's city should match the request's city.
- `fx_rates` must have a row for every day. Q3 falls back to the latest earlier rate.
- A request can be `accepted` with no trip row if someone runs the UPDATE without the INSERT. The D4 statement does both in one statement; a reconciliation query (`accepted` requests with no trip) is part of D3.
- The status-guard triggers fire on `UPDATE OF status` only. Fare, driver or request on an already-completed trip can still be changed by an UPDATE that leaves `status` alone. In production we would REVOKE UPDATE on these columns from the app role, or widen the trigger to block every change once a trip is in a final status.
- Requests cancelled **before** acceptance carry no reason. Q7 covers post-accept cancellations only (see D1).
