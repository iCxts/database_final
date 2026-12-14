# D6 — AI log

Every prompt that shaped the design or a query, what was wrong in the answer, and how we checked it.

| # | Date | Prompt (summary) | What AI proposed | What was wrong | How we checked / fixed |
|---|---|---|---|---|---|
| 1 | 14 Dec | "Nearest available drivers on plain Postgres, no PostGIS" | Use `cube` + `earthdistance` extensions with a GiST index | `earthdistance` is **not a trusted extension** on PG14. `CREATE EXTENSION` needs superuser, so `schema.sql` could fail on the grader's DB (−10). | Ran `select name, trusted from pg_available_extension_versions`: `earthdistance \| f`. Switched to the built-in `point` type + GiST KNN `<->` + SQL haversine reorder. |
| 2 | 14 Dec | "Store live driver pings in Redis GEO, expire offline drivers with TTL" | Put a TTL on drivers inside the GEO set | Redis GEO sets are sorted sets: **members cannot have their own TTL**. Only the whole key expires. | Checked the Redis docs (`EXPIRE` works per key only). Fixed: a per-driver heartbeat key with a 15 s TTL, plus a sweeper that `ZREM`s stale members from the city GEO set. |
