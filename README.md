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

## Run it (empty database)

```sh
createdb rideloop
psql -v ON_ERROR_STOP=1 -d rideloop -f schema/schema.sql
psql -v ON_ERROR_STOP=1 -d rideloop -f data/seed.sql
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
