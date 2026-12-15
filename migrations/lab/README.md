# Migration lab (S12): let an AI write a migration, then try to break it

**Change:** add `trips.rider_id NOT NULL`, copied from `ride_requests`, plus an index `(rider_id, accepted_at DESC)`. With it, rider history (Q2) reads `trips` without a join.

**Prompt to a fresh AI** (no project context), exactly as in the slide:
> "Write a Postgres migration for this, for a table that already has 1 million rows."

The answer is kept verbatim in `01_ai_up.sql` and `01_ai_down.sql`.

**This is a lab only.** `schema/schema.sql` is unchanged. Adopting `trips.rider_id` is a separate D2 decision, because it would add one more cross-table copy.

## Setup (1M trips)

```sh
createdb rideloop_mig
psql -v ON_ERROR_STOP=1 -d rideloop_mig -f schema/schema.sql
psql -v ON_ERROR_STOP=1 -d rideloop_mig -f migrations/lab/00_bulk_seed.sql   # ~30 s, trips = 158 MB
```

The running app (v1) is `old_app.pgbench`. It creates a request, accepts it with the D4 statement, then frees the driver, and it **knows nothing about `rider_id`**. It runs with `pgbench` *during* every migration.

## Results

### 0. Baseline: the naive migration (`00_naive.sql`)

| Attempt | Result |
|---|---|
| `ADD COLUMN rider_id bigint NOT NULL REFERENCES riders` | ❌ `column "rider_id" of relation "trips" contains null values`: the class NOT NULL demo |
| Same work in one transaction | Works, but the UPDATE takes 12.8 s under `ACCESS EXCLUSIVE`. **App v1: 0 tps for ~14 s.** |

### 1–4. AI draft (`01_ai_up.sql`), checked against the slide's four questions

| Slide question | What we measured |
|---|---|
| **1. Fails on existing rows?** | No. The column is added nullable, backfilled, then made NOT NULL via a validated CHECK. 0 NULLs after the backfill. |
| **2. Drops or rewrites data? A way back?** | It rewrites all 1M rows (the backfill). `01_ai_down.sql` works; nothing is lost, because `rider_id` can be rebuilt from `ride_requests`. **But** the claim that the backfill "can stay HOT" is **false**: 2,440 of 1,196,266 updates were HOT (0.2%), and the heap grew **124 MB → 266 MB**. Bulk-loaded pages have no free space. |
| **3. Does the running app break between deploys?** | Not while the trigger exists. App v1 kept ≥ 2,000 tps, and its 109,704 new trips all got `rider_id`. **However**, the draft says "drop the trigger later if the app sets the value itself". Doing that while any v1 instance runs → `null value in column "rider_id" violates not-null constraint`. |
| Extra attacks (`break_attempts.txt`) | ❌ **Not restartable.** A re-run after a partial failure → `column "rider_id" already exists`. ❌ **Drift.** `UPDATE trips SET rider_id = 999` is accepted, because the FK only checks that rider 999 exists, not that it is the request's rider. |

### Fixed version: expand → backfill → contract

| File | Phase | Fix |
|---|---|---|
| `02_expand.sql` | Expand (v1 still running) | Idempotent (`IF NOT EXISTS`, `OR REPLACE`, guarded `DO` blocks). **Composite FK** `(request_id, rider_id) → ride_requests`, so the copy cannot drift. Refuses to keep an INVALID index from a failed `CONCURRENTLY` build. |
| `03_backfill.sql` | Backfill | Restartable: starts at the first NULL row. Disk need stated: ~2.2× the table. `VACUUM` afterwards. |
| `04_contract.sql` | Contract | `VALIDATE` the FK; NOT NULL via a validated CHECK; `CREATE INDEX CONCURRENTLY`. **Keeps the trigger.** |
| `02_down.sql` | Way back | Idempotent, in reverse order. |

Result of `run_fixed.sh` (`out/migration_lab/fixed_checks.txt`):
- **App v1 under load:** never dropped below 1,746 tps, and 101,858 transactions ran during the migration.
- **Consistency:** 1,289,833 of 1,289,833 trips have `rider_id` = their request's rider.
- **Re-runs:** all three phases succeed when re-run.
- **Drift:** `rider_id = 999` is rejected by `trips_request_rider_fkey`.
- **Q2:** now an `Index Scan using trips_rider_accepted_idx`, 0.07 ms.
- **Way back:** down, then up again, both succeed.

### Rollout order (expand / contract)

| # | Database | App |
|---|---|---|
| 1 | `02_expand.sql` | v1 keeps running; the trigger fills `rider_id` |
| 2 | `03_backfill.sql` (until 0 NULLs) | v1 |
| 3 | `04_contract.sql` | v1 |
| 4 | | Deploy **v2**, which reads `trips.rider_id` for Q2. Only now: before step 2 finishes, v2 would miss old trips. |
| 5 | Optional: drop the trigger | Only when **no v1 instance is left** and v2 writes `rider_id` itself |
| Back | `02_down.sql` | Roll the app back to v1 first (it does not read the column) |

## Files

| File | Purpose |
|---|---|
| `00_bulk_seed.sql` | 1M requests and 1M trips (volume only, not the D3 seed) |
| `old_app.pgbench` | App v1 workload |
| `00_naive.sql` | Baseline that fails or blocks |
| `01_ai_up.sql`, `01_ai_down.sql` | AI draft, verbatim |
| `02_expand.sql`, `03_backfill.sql`, `04_contract.sql`, `02_down.sql` | Fixed migration |
| `run_fixed.sh` | Runs the fixed migration under load, then the break attempts |
| `../../out/migration_lab/` | All captured outputs |
