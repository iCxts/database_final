# D5: Architecture Decision Records

Numbers come from D1 and from our measurements:
- `bench/run_d5_bench.sh`, `bench/run_d5_unlogged.sh` → `out/d5_bench.txt`;
- `bench/run_d5_isolation.sh` → `out/d5_isolation.txt`;
- `critical/race_test.sh` → `out/race_test.txt`.

The measurements ran on a laptop (Apple Silicon, PG 14, Redis 7 in Docker). The **ratios** between options matter more than the absolute values.

---

# ADR-1: Latest driver locations in one UNLOGGED Postgres table, no Redis

**Status:** accepted (revised after review, 15 Dec 2026) · **Date:** 15 Dec 2026

## Context
- **Write rate:** at peak, **2,000 online drivers** each send a ping every **5 s**. That is **400 writes/s**, or **34.6M pings/day**.
- **Read rate:**
  - riders tracking their driver: **~240 reads/s**;
  - nearest-driver search: ~6/s.
- **Freshness:** ≤ 5 s. Only the **latest** position matters.
- **Business data:** ~5 writes/s at peak, ~10 GB/year.
- **Keeping every ping:** 12.6B rows/year (~5 TB), so raw history is rejected. The question is where the *latest* position lives.

## Options considered
1. **Postgres, normal (logged) table, UPSERT per ping.**
   - ➕ **Measured 40,000+ upserts/s**: 400/s is ~1% of capacity, at 1.3 ms. One system.
   - ➖ **620 B WAL per ping, about 20 GB/day** of throwaway data in backups and replicas.
   - ➖ 0% HOT updates, because `pos` is indexed. In a 10-minute run at the real 400/s (240k pings), default autovacuum ran 11 times and **kept the table small** (752 kB heap + 1.9 MB GiST). It only falls behind at full speed (40k/s → 58 MB).
2. **Postgres, `UNLOGGED` table, UPSERT per ping.** (chosen)
   - ➕ **Measured 41 B WAL per ping** (15× less) at the same ~1.2 ms. Nothing to back up.
   - ➕ Same database and transactions as trips.
   - ➖ Not replicated, so tracking reads must hit the primary.
   - ➖ Emptied after a crash.
   - ➖ Still needs vacuum.
3. **Redis GEO, with Postgres for trips.**
   - ➕ Measured 330,000 GEOADD/s and 0.7 ms GEOSEARCH, in 240 KB of memory.
   - ➖ A second system to run and monitor.
   - ➖ Two sources of truth for "available".
   - ➖ GEO members can't expire (we verified this), so it needs a heartbeat key + sweeper + status-gated ping script (AI review objection 2).

## Decision
**Option 2.** Our first draft chose Redis "for isolation". **We measured that claim and it failed:**
- with 400 pings/s + 240 reads/s on the same primary, accept-path latency showed **no consistent degradation**. Run in both orders, p50 was 5.5 → 5.2 ms (alone first) and 7.9 alone vs 6.3 ms loaded (loaded first). The noise between runs is bigger than any effect (`out/d5_isolation.txt`);
- at our numbers, Redis adds a system and a consistency problem without fixing a measured one;
- UNLOGGED removes the only real cost of option 1, the WAL volume.

## Consequences
- **Easier:**
  - one system;
  - the accept statement and positions live in one database;
  - Q1 is plain SQL (GiST KNN, 0.2 ms).
- **Harder / downsides:**
  - Ping traffic sits on the primary.
  - After a crash or failover the table is **empty**. Matching is blind for ~5 s until the next pings arrive.
  - Tracking reads can't move to replicas.
  - Autovacuum must keep up with ~400 dead tuples/s (monitor `n_dead_tup`).
- **Operate:**
  - **No backup** for this table, on purpose.
  - Alerts on:
    - `max(now() - updated_at)` for online drivers (> 60 s);
    - autovacuum lag;
    - primary CPU.
- **Revisit (→ Redis, option 3) if:**
  - online drivers exceed ~10,000 (2,000 writes/s);
  - tracking reads need replicas;
  - accept p99 rises when ping load is on.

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
