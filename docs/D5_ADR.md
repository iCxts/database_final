# D5: Architecture Decision Records

Numbers come from D1 and from our measurements:
- `bench/run_d5_bench.sh` and `bench/run_d5_unlogged.sh` → `out/d5_bench.txt`;
- `critical/race_test.sh` → `out/race_test.txt`.

The measurements ran on a laptop (Apple Silicon, PG 14, Redis 7 in Docker). The **ratios** between options matter more than the absolute values.

---

# ADR-1: Live driver locations in Redis GEO; Postgres keeps trips and a cache snapshot

**Status:** accepted (draft for Checkpoint 2) · **Date:** 15 Dec 2026

## Context
- **Write rate:** at peak, **2,000 online drivers** each send a GPS ping every **5 s**. That is **400 writes/s**, or **34.6M pings/day**.
- **Read rate:**
  - riders track their assigned driver's position, about **240 reads/s** at peak (1,200 concurrent trips ÷ 5 s);
  - matching runs a nearest-driver search, about 6/s.
- **Freshness:** positions must be **≤ 5 s** old. Only the **latest** position of each driver matters for matching.
- **Retention (D1):** off-trip pings are not kept. On-trip pings are kept as a downsampled route.
- **Business data is small by comparison:**
  - ~143k transactional writes/day (≈ 5/s at peak);
  - ~10 GB/year without routes.
- **Keeping every ping in Postgres** would be 12.6 billion rows/year, about **5 TB/year** at 200 B per row × 2 for indexes. So **"store every ping" is out**. The question is where the *latest* position lives.

## Options considered

### 1. Postgres only: `driver_last_location`, a normal (logged) table, one UPSERT per ping
- **Pros:**
  - **Capacity is not a problem.** We measured **42,000 upserts/s**, about 100× the need. At 400/s the latency is **1.3 ms**.
  - One system, one backup, transactional with trips.
- **Cons:**
  - **WAL:** each ping writes **520 B** of WAL, about **17 GB/day**. That is roughly 99% of all WAL for data we throw away, and it is replicated, archived and backed up.
  - **HOT updates: 0%**, because `pos` is indexed.
  - **Bloat:** after ~640k pings, the 2,000 live rows took **18 MB of heap + 41 MB of GiST index** (from 136 kB + 112 kB). This needs aggressive autovacuum on the same primary that runs the accept path.

### 2. Postgres only: the same table as `UNLOGGED`
- **Pros:**
  - Measured **39 B of WAL per ping** (13× less) at the same 1.2 ms latency.
  - Emptied after a crash, which is acceptable for a cache.
  - Still a single system.
- **Cons:**
  - The bloat and vacuum churn from option 1 remain.
  - **Not available on replicas**, so the 240 tracking reads/s must hit the primary.
  - The ping traffic, ~640 ops/s, shares CPU and connections with the money path.

### 3. Redis GEO for live positions + a Postgres snapshot (chosen)
- **Pros:**
  - Built for this: **303,000 GEOADD/s** measured (0.2% of capacity used).
  - **GEOSEARCH p50 0.7 ms** (worst case: all 2,000 drivers at one point).
  - 2,000 drivers take **200 KB** of memory.
  - No WAL, and no vacuum on the database that holds fares.
  - Ping spikes cannot slow down the accept transaction.
- **Cons:**
  - A second system to run and monitor.
  - **No durability**: we set `--save "" --appendonly no`.
  - **GEO members cannot expire**: we verified that a member survives after its heartbeat key expired. So we need a **heartbeat key with a 15 s TTL plus a sweeper** that `ZREM`s stale drivers.
  - Two sources of truth for position: Redis (≤ 5 s old) and the Postgres snapshot (≤ 30 s old).

## Decision
**Option 3.** The main reason is **not capacity**: Postgres can take 400 writes/s (option 1 measured 100× headroom).

The reason is **isolation**: **~640 ops/s of throwaway traffic** (400 writes + 240 reads) should not share WAL, vacuum and connections with the ~5 writes/s that carry money and the D4 accept rule.

Postgres keeps:
- every trip, fare, rating and the accept transaction (D4);
- **`driver_last_location` as an `UNLOGGED` snapshot**, flushed from Redis every 30 s (2,000 rows per flush). As a logged table the flush alone would cost ~3 GB WAL/day; UNLOGGED reduces that 13×.

The snapshot answers Q1 in SQL (KNN + GiST, **0.5 ms** measured) and is the fallback.

## Consequences
- **Easier:** matching and tracking scale independently of the trip database. The primary's WAL and backups contain only business data.
- **Harder:** we run Redis and the sweeper, and a position can be ≤ 30 s stale in SQL reports. On accept, the app must also `ZREM` the driver from the available set. If that call fails, the driver keeps showing as available until the sweeper or the next ping fixes it. Postgres still prevents a double trip, via the partial unique index.
- **Failure modes:**
  - **Redis down:** the ping service writes straight to the UNLOGGED Postgres table. That is option 2, already measured at 400/s and 1.2 ms. Matching keeps working, slower.
  - **Postgres down:** no new accepts. Positions stay live, but nobody can be matched.
- **Operate and monitor:**
  - Redis memory and connections;
  - sweeper lag (members whose heartbeat has expired);
  - snapshot age (`max(now() - updated_at)` ≤ 60 s);
  - alert if the GEO set size ≠ the number of heartbeat keys by more than 5%.
- **Revisit if:**
  - we need **location history** (heatmaps, ETA models): add a stream into object storage or an analytics store, not Postgres;
  - **online drivers exceed ~50,000** (10k writes/s): shard GEO keys by district;
  - **the team cannot operate Redis**: fall back to option 2, which needs no schema change.

---

# ADR-2: Make "accept" safe with one conditional UPDATE, not locks or SERIALIZABLE

**Status:** accepted · **Date:** 15 Dec 2026

## Context
- **Rule (D1, "must never happen" #1):** a request is accepted by **exactly one** driver, even if 3 press Accept in the same instant.
- **Volume:** about 1 accept/s at peak. Losers must get a **clean "already taken"**, not an error.

## Options considered
1. **`SELECT … WHERE status='open'`, then `INSERT`** (check-then-act).
   - ➕ Simple.
   - ➖ **Measured:** 3 drivers all got request 202 (`out/race_test.txt`, Part 3).
2. **`SELECT … FOR UPDATE`, then `UPDATE` + `INSERT`** in a transaction.
   - ➕ Correct.
   - ➖ 3 round trips while holding the lock; if the app crashes mid-way, the lock lasts until the timeout.
3. **SERIALIZABLE isolation.**
   - ➕ Correct for any logic.
   - ➖ Losers get serialization errors (40001) and the app needs a retry loop. Overkill for one row.
4. **UNIQUE (`trips.request_id`) only.**
   - ➕ Correct.
   - ➖ Losers get an error (23505), and the request status must be fixed separately.
5. **One statement: `UPDATE … WHERE status='open' RETURNING` feeding `INSERT INTO trips`** (chosen).

## Decision
**Option 5** at READ COMMITTED, with **option 4 kept as a backstop**.

- The row lock serialises the drivers. Losers re-check `status='open'`, update 0 rows and insert 0 rows.
- The driver and vehicle rows are read **`FOR SHARE`**, so a suspension that happens at the same moment either waits for the accept or makes it find no eligible driver.
- The statement also checks the driver is active, in the same city, and has a vehicle of the requested type.

**Measured (`out/race_test.txt`):**
- 3 simultaneous sessions → 1 trip; the 2 losers waited on `transactionid` / `tuple` locks, then got 0 rows.
- **Stress:** 200 requests × 3 drivers = 600 attempts → **200 trips, 0 requests with 2+ trips, 0 accepted requests without a trip**. In 149 of the 200 requests, all three attempts were released before the winner finished (median release spread 8 ms), so the overlap is real, not sequential.
- **1 driver × 3 requests:** 1 trip. Two get `23505 trips_one_active_per_driver`, and those requests stay `open` for other drivers.
- **Suspension during accept:** the v1 statement (driver row not locked) gave a trip to a driver who was suspended at commit. With `FOR SHARE`: 0 trips.

## Consequences
- **Easier:** one round trip, no retry loop, no app-level locking.
- **Downside:** `FOR SHARE` makes an ops action (suspending a driver) wait up to one accept, about 10 ms.
- **Downside:** correctness depends on the app always using this statement. A hand-written INSERT would only be stopped by UNIQUE, with an error. A driver who is already busy gets a 23505 error from the "one active trip" index, and the app must map it to "you already have a trip".
- **Revisit if:** accepting ever spans **more than one row**, for example batching several riders into one car (pooling). Then use `SELECT … FOR UPDATE` in a fixed lock order, or SERIALIZABLE with retries.
