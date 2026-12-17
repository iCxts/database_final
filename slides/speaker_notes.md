# RideLoop: speaker notes (about 15 min, then Q&A)

Slides were redone on 17 Dec: same numbers, more diagrams, plainer titles. Handover Mek → Shin after slide 7: "Shin will show how fast this is, and how Accept stays safe."

Timing follows the README D7 plan. Presenters: **Kittiphon Phonphan (Mek)**, slides 1–7 (about 7:45), and **Korn-ake Suvarattananon (Shin)**, slides 8–12 (about 8:00). Every number is from `out/` or the database; see the source in brackets.

| Slide | Topic | Time | Presenter |
|---|---|---|---|
| 1 | Title | 0:15 | Mek |
| 2 | Case and numbers | 2:00 | Mek |
| 3 | ERD | 1:30 | Mek |
| 4 | Must-never-happen rules | 1:30 | Mek |
| 5 | Denormalisations | 1:00 | Mek |
| 6 | Data | 0:30 | Mek |
| 7 | 8 questions and cross-checks | 1:00 | Mek |
| 8 | Performance, before/after | 1:30 | Shin |
| 9 | Critical write and race test | 3:00 | Shin |
| 10 | ADR-1: UNLOGGED, no Redis | 1:30 | Shin |
| 11 | ADR-2 and AI mistakes | 1:30 | Shin |
| 12 | Limits and next steps | 0:30 | Shin |

Live demo (optional, from the README's "live query demo" slot): `psql -d rideloop -f queries/queries.sql` after `data/refresh_locations.sql`. Q1 only shows drivers pinged in the last 60 seconds, so refresh right before.

---

## 1. Title
- RideLoop: ride sharing in Barcelona and Singapore. One PostgreSQL 14 database, no extensions.
- Say the design decision up front: most of the load is driver pings, so the design is built around them.

## 2. Case and numbers [D1]
- 2,000 online drivers ping every 5 s: **400 writes/s**, about 34.6M a day.
- About 30k ride requests and 24k trips a day. Peak: about 240 tracking reads/s.
- Downtime: 99.9% target, RTO 2 min, **RPO 0 for trips and fares**.
- Caveat: the seed data is a scaled-down copy (159,895 requests), not these volumes.

## 3. ERD [`schema/erd_dbdiagram.png`]
- 12 tables. Trips hang off ride requests; each trip has one request, so one trip per request.
- Left side is the simple story (request → trip → rating, plus the live location table); right side is the full diagram.
- Point to `driver_last_location`: the only UNLOGGED table, one row per driver, and why (ADR-1).
- Note the composite FKs (vehicle matches driver and type) on the diagram.

## 4. Must-never-happen rules [D2]
- Walk the table: each rule is a database constraint, not application code.
- "34 of 34 constraint tests pass": `schema/test_schema.sh` loads schema.sql into an empty DB and runs every rule.
- Mention the bug that a test "passed for the wrong reason" and how it was fixed (AI log entry 3).

## 5. Denormalisations [D2 normal form]
- Six deliberate copies. Each one is guarded by a constraint, so it cannot drift.
- Not stored on purpose: average rating, trip duration, EUR fare. Computed, so they cannot go stale.

## 6. Data [D3]
- 159,895 requests, 128,119 trips (115,360 completed, 12,759 cancelled), 5,000 riders, 400 drivers, 80,845 ratings.
- Same seed every run: regenerating gives a byte-identical file.
- Realism checks: top rider 144 trips, no overlapping rides, no trip without an FX rate.

## 7. The 8 questions [D3]
- Headline results: Q1 nearest driver 0.42 km away in the seed; Q3 total €1,395,906.84; Q4 average pickup 380 s; Q5 34 low-rated drivers; Q6 peak hour 18:00 in both cities; Q7 cancellation rate 9.96%; Q8 22,077 rider-months.
- Point at the cross-check column: each question has a second, independent route that must agree.

## 8. Performance [D3, `out/d3_before.txt`, `out/d3_after.txt`]
- Q2 rider history: 21.1 ms to 0.76 ms with the (rider_id, requested_at DESC) index.
- Q1: the planner keeps a seq scan at 400 drivers, and that is correct. The GiST index is forced only in `out/d3_q1_index_forced.txt`, as a demonstration. Do not claim the index is used by default.
- Single laptop runs; treat small differences as noise.

## 9. Critical write and race test [D4, `out/race_test.txt`]
- One conditional UPDATE accepts a request, and the trip insert is backed by UNIQUE(request_id) and the active-trip index.
- Committed result: 200 requests × 3 drivers, 200/200 exactly one winner. The broken check-then-insert version gave one request to 3 drivers.
- Caveat if asked: a rerun today (`out/race_test_rerun.txt`) kept correctness, but the overlap figure moved (139 vs 149), and the Part 1b lock-wait was not caught that run. Timing is not stable; correctness is.

## 10. ADR-1 [D5, `docs/D5_ADR.md`]
- Measured: 400 pings/s is about 1% of Postgres capacity; UNLOGGED cuts WAL per ping from 620 B to 41 B.
- Redis was our first choice; the "isolation" argument failed the measurement, so we dropped it.
- Costs we accept: empty table for about 5 s after a crash; tracking reads on the primary.
- Revisit triggers: over 10,000 online drivers, tracking needs replicas, or accept p99 rises under ping load.

## 11. ADR-2 and AI mistakes [D5, `docs/D6_ai_log.md`]
- The AI's `earthdistance` extension needs superuser on PG14: rejected after checking `pg_available_extension_versions`.
- Our v1 accept let a driver suspended mid-accept win: reproduced, then fixed with FOR SHARE.
- Today's D3 cross-check bugs (Q7 and Q8) were caught by running the checks, and are logged as entry 12.

## 12. Limits and next steps
- The race timing varies between runs; correctness does not.
- Analytics (Q3 to Q8) need a materialised view or DuckDB at larger scale.
- The live table has no backup on purpose, so RPO 0 covers trips and fares only.
- Add: Singapore is ~170 ms from one EU server, so production needs one stack per region.

## Likely questions
- **Why no Redis?** Measured: no accept-path slowdown at our load, and Redis adds a second source of truth. Revisit above 10,000 drivers.
- **Why UNLOGGED?** Positions expire in 5 s; losing them on a crash costs nothing but a few seconds of blind matching.
- **Is the Q1 index used?** Not at 400 drivers. The planner chooses the seq scan.
- **Can a driver hold two trips?** No: partial unique index on active trips per driver.
