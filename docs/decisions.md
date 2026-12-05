# Decisions and findings

Everything under "Confirmed" was observed on a running system (SurrealDB 4.x in
Docker, PostgreSQL 16, dataset of 200 customers / 300 subscriptions / 60,000
usage events / 600 invoices). Items under "Pending" have not been measured yet.
At this size every query runs in about a millisecond, so **no performance
conclusions should be drawn from the timings below**.

## Confirmed

### 1. Schema loads as designed
`INFO FOR DB` and `INFO FOR TABLE` showed all six tables, their fields and indexes.
- `subscribes_to` is a real edge table: `TYPE RELATION IN account OUT offer`.
- SurrealDB normalises what I wrote: `IN` is stored as `INSIDE`, and
  `option<T>` is displayed as `none | T`.
- Declaring `lines.*.description` etc. auto-created a `lines.*` object field.

### 2. Migration is verified, not assumed
The TypeScript loader compares Postgres and SurrealDB after loading: row counts
match for all six entities, and the invoice grand total matches (33396.00 in
Postgres, shown as 33396 by SurrealDB, which drops trailing zeros).
Money is loaded as `Decimal`; `usage_event` totals come back as exact decimals
(for example `16.0811dec`), so no floating-point drift.

### 3. Date versus timestamp boundaries
Q1 returned 25 rows on Postgres and 26 on SurrealDB. Postgres compared DATE
values; SurrealDB compared timestamps, so `now() + 30d` reached into the
afternoon of the 30th day. Aligning to midnight with `time::floor(time::now(), 1d)`
made both return the same 25 rows. Lesson: migrated `DATE` columns become
`datetime`, and "today" must be defined explicitly.

### 4. Graph paths return one row per path
Q3 (`account:1->subscribes_to->offer<-subscribes_to<-account`) first returned
37 rows including account:1 itself, with some accounts twice (one row per shared
offer). Wrapping it in `array::distinct` and `array::complement(..., [account:1])`
gives 35 distinct other accounts. A Postgres self-join needs the same
`DISTINCT` and self-exclusion.

### 5. Index use depends on how the filter is written (confirmed)
- Q1 filter with both bounds computed inline via `time::floor(time::now(), 1d)`:
  `TableScan` + `Filter` (25 rows).
- Same filter with the bounds computed first (`LET $today = ...`) or written as
  literal datetimes: `IndexScan` on `subscribes_contract_end` (25 rows). The plan's
  `access` field shows the parameter resolved to concrete dates.
- Conclusion: for this query shape on this version, compute time bounds into a
  parameter (or in the application) instead of calling functions inline on an
  indexed field. Timings are single runs on 300 rows and not meaningful; re-check
  the plan at 100x volume.

### 6. Postgres plans for Q1, before and after adding an index
- Before any index on `contract_end`: sequential scans on `subscription` and
  `account`, 25 rows, execution 0.321 ms, planning 2.1 ms.
- After `CREATE INDEX subscription_contract_end`: Bitmap Index Scan on that index
  feeding a Bitmap Heap Scan (3 heap blocks), execution 0.144 ms, planning 2.4 ms.
  I expected Postgres to keep the sequential scan at 300 rows; it used the index
  because the filter is selective (about 24 of 300 rows estimated).
- Timings are single runs and the difference is not meaningful at this size.
- Contrast with SurrealDB: Postgres used its index with `current_date` in the
  predicate, whereas SurrealDB did not use its index with `time::floor(time::now(), 1d)`
  inline. Observed behaviour only; the cause on the SurrealDB side is not confirmed.
- The post-index run returned 26 rows, not 25, because the run was on a different
  day (the window moved). Re-check with `SELECT current_date;` before comparing
  row counts across runs.

### 7. Operational notes (Windows + Docker + Git Bash)
- Git Bash rewrites `/surreal` into a Windows path; use `//surreal` or set
  `MSYS_NO_PATHCONV=1`.
- `surreal sql` reads piped input line by line, so every statement must be on a
  single line.
- A native Postgres on the host shadowed the container on 5432 and 5433; the
  container now publishes on 55432.

### 8. Scale 10 run: 300,000 usage events (confirmed, with caveats)
Dataset: 2,000 customers and accounts, 3,000 subscriptions, 300,000 usage events,
6,000 invoices (scale=10, events=100).
- **Migration verified at this size.** All row counts match, invoice total matches
  (332040.00), and the usage charge total matches exactly (75051.1656), so exact
  decimals survive at volume.
- **Query results match.** Q1 returned 231 rows, Q2 3 rows and Q3 360 rows on both
  databases.
- **Timings (median ms, 20 runs, includes round trip and driver decoding):**

  | Query | Postgres | SurrealDB (HTTP) |
  |---|---|---|
  | Q1 bounds as parameter | 2.62 | 15.50 |
  | Q1 function inline | - | 15.55 |
  | Q2 usage by kind, one subscription | 0.51 | 14.56 |
  | Q3 shared offers | 1.42 | 15.20 |

- **Interpretation (not a conclusion).** SurrealDB's times are nearly identical
  (about 15 ms) for three very different queries, which points to a fixed
  per-request cost, not query execution. Earlier `EXPLAIN FULL` showed
  server-side execution well under 2 ms. So these numbers mostly measure the HTTP
  call path on this Windows/Docker setup and **must not be read as "SurrealDB is
  slower"**. The inline-versus-parameter difference for Q1 is invisible here for the
  same reason, and because 3,000 subscriptions is too few for a table scan to hurt.
- Follow-ups were run; see section 9.

### 9. Connection overhead resolved; revised timings at scale 10 (confirmed)
Section 8's flat ~15 ms for SurrealDB was connection overhead. Switching the
benchmark from HTTP to a WebSocket connection removed most of it, and using
`127.0.0.1` instead of `localhost` helped further on Q2. (The exact mechanism inside
the HTTP path was not investigated.)

Median ms over 20 runs, 300,000 usage events:

| Query | Postgres | SurrealDB HTTP | SurrealDB WS (localhost) | SurrealDB WS (127.0.0.1) |
|---|---|---|---|---|
| Q1 bounds as parameter | 1.95 | (not captured) | 6.11 | 5.44 |
| Q1 function inline | - | 15.58 | 11.73 | 11.17 |
| Q2 usage by kind, one subscription | 0.49 | 15.02 | 3.46 | 1.69 |
| Q3 shared offers (graph path vs self-join) | 1.30 | 15.03 | 2.03 | 2.01 |

Postgres figures are from the 127.0.0.1 run. Row counts matched on every query.

What the revised numbers support:
- **Q2 uses its index on the big table.** `EXPLAIN FULL` showed an `IndexScan` on
  `usage_sub_ts` with access `[subscribes_to:1]`, 3 output rows, 287,904 ns
  (about 0.29 ms) server-side. The rest of the ~1.7 ms is the round trip and decoding.
- **Q1 inline versus parameter now differs by about 2x** (11.17 vs 5.44 ms),
  consistent with the earlier `TableScan` versus `IndexScan` plan finding. The plan
  was not re-checked at this data size.
- **Q3 is the closest result.** The graph path took about 2.0 ms against 1.3 ms for
  the Postgres self-join.
- **Postgres is faster on all three queries in this setup**, by roughly 1.5x (Q3) to
  3.4x (Q2). Q1 returns 231 rows, each following two record links, which is the
  heaviest per-row work.

Limits: single client, Docker Desktop on Windows, SurrealDB on in-memory storage
against Postgres on disk with its own caching, default settings on both, one
dataset. Q2 showed a 28 ms p95 outlier in one run, so repeat with more runs
(`RUNS=50`) before quoting p95. These results describe this setup, not the
databases in general.

## Pending (fill in after running)
- [x] `surreal/03_index_test.surql`: Variant A (parameter) and Variant B (literal
      dates) both produce `IndexScan` (see section 5).
- [x] Postgres Q1 plan after `CREATE INDEX subscription_contract_end`: bitmap index
      scan (see section 6).
- [ ] Repeat Q1 to Q4 at larger scale (see README, "Scale test") and record plans
      and timings: `scale/seed_scaled.sql`, `npm run load`, `npm run bench`.

## Modelling decisions (design rationale, not yet benchmarked)
| Choice | Reason |
|---|---|
| Legacy IDs kept as record IDs | Row-by-row verifiability |
| `subscription` as `subscribes_to` edge | A relationship with its own properties; enables path queries |
| Invoice lines embedded in `invoice` | Always read together; never queried alone |
| `decimal` for money | Exact billing arithmetic |
| Composite index on `usage_event(subscription, event_ts)` | Matches the main access pattern |
