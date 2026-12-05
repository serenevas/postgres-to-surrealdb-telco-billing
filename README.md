# Postgres to SurrealDB: a verified migration of a telecom billing dataset

A reproducible migration of a relational telecom billing dataset (customers, accounts,
subscriptions, usage events, invoices) from PostgreSQL into SurrealDB, with:

- a **hand-modelled SurrealQL schema** (graph edges, embedded documents, exact decimals)
- a **TypeScript loader that proves the migration is correct** (row counts and money totals compared)
- a **benchmark** that runs the same business queries on both databases
- the **findings and gotchas** found along the way, including the ones that surprised me

All data is synthetic. Everything runs locally in Docker.

> Tested on: SurrealDB `4.0.2 for linux on x86_64`, PostgreSQL `postgres (PostgreSQL) 16.16 (Debian 16.16-1.pgdg13+1)`, Node `v24.18.0`,
> Docker Desktop on Windows. Results describe this setup, not the databases in general.

## Results at a glance

### Migration correctness

| Check | Scale 1 (60,000 usage events) | Scale 10 (300,000 usage events) |
|---|---|---|
| Row counts (6 entities) | all match | all match |
| Invoice grand total | 33,396.00 = 33,396 | 332,040.00 = 332,040 |
| Usage charge total (decimal) | not checked | 75,051.1656 = 75,051.1656 |

Money is stored as `decimal`, so totals stay exact: no floating-point drift at 300,000 rows.

### Query timings (scale 10, median ms of 20 runs)

| Query | Postgres | SurrealDB |
|---|---|---|
| Q1 contracts ending in 30 days (231 rows; 4-table join vs record links) | 1.95 | 5.44 |
| Q1, same, with a function called inline in `WHERE` | - | 11.17 |
| Q2 usage by kind for one subscription (3 rows out of 300,000) | 0.49 | 1.69 |
| Q3 accounts sharing an offer (360 rows; self-join vs graph path) | 1.30 | 2.01 |

Row counts matched on every query. Postgres was faster on all three in this setup.
**Read the limits before quoting these**: single client, SurrealDB on in-memory storage
against Postgres on disk, default settings on both, one synthetic dataset.

## Findings worth knowing

1. **HTTP versus WebSocket changed timings about tenfold for small queries.** Over HTTP,
   three very different SurrealDB queries all took about 15 ms; over WebSocket they took
   1.7 to 5.4 ms. A flat number across different queries means you are measuring the call,
   not the query. (The mechanism inside the HTTP path was not investigated.)
2. **Index use depended on how the filter was written.** Computing a date bound with a
   function inline in `WHERE` gave a `TableScan`; computing it first into a parameter, or
   using a literal, gave an `IndexScan`. At scale 10 the inline version took about twice
   as long. Postgres used its index with `current_date` in the filter.
3. **Dates become timestamps.** A Postgres `DATE` filter returned 25 rows and the
   equivalent SurrealDB filter 26, because "30 days from now" reached into the afternoon.
   Flooring "today" to midnight fixed it.
4. **Graph paths return one row per path.**
   `account:1->subscribes_to->offer<-subscribes_to<-account` returned 37 rows, including
   account 1 and duplicates. Deduplicating gave 35 accounts, and the Postgres self-join
   needs the same `DISTINCT` and self-exclusion.

More detail: [`docs/decisions.md`](docs/decisions.md). Every query explained in plain
language: [`docs/queries-explained.md`](docs/queries-explained.md).

## Modelling choices

| Postgres | SurrealDB | Why |
|---|---|---|
| `subscription` table | `subscribes_to` edge, account to offer | A relationship with its own properties; enables path queries |
| `invoice_line` table | Embedded `lines` array on `invoice` | Always read with the invoice |
| `NUMERIC` money | `decimal` | Exact billing arithmetic |
| `SERIAL` IDs | Legacy ID kept as record ID (`customer:1`) | Row-by-row verifiability |
| `usage_event` | Own table linked to the edge, index on (subscription, time) | High volume, queried per subscription |

## Quick start

```bash
docker compose up -d          # Postgres on 55432 (seeded), SurrealDB on 8000

# Load the SurrealQL schema
#   Windows Git Bash: use //surreal (or MSYS_NO_PATHCONV=1); macOS/Linux: /surreal
docker compose exec -T surrealdb //surreal sql --endpoint http://localhost:8000 \
  --user root --pass root --hide-welcome < surreal/01_model.surql

cd loader && npm install
npm run load                  # migrate and verify counts and totals
npm run bench                 # compare timings (RUNS=50 for more repetitions)
```

### Try a bigger dataset

```bash
# from the project root: regenerate Postgres data (wipes and reseeds)
docker compose exec -T postgres psql -U postgres -d telco -v ON_ERROR_STOP=1 \
  -v scale=10 -v events=100 -f - < scale/seed_scaled.sql
cd loader && npm run load && npm run bench
```

`scale` multiplies customers (200 each) and `events` sets usage events per subscription.
The SurrealDB container is in-memory, so give Docker Desktop enough RAM for larger runs.

## What is in the repo

| Path | Purpose |
|---|---|
| `postgres/` | Schema and seed (run automatically on first start) |
| `scale/seed_scaled.sql` | Parameterised seed for larger datasets |
| `surreal/01_model.surql` | Hand-modelled SurrealQL schema |
| `surreal/02_queries.surql`, `03_index_test.surql` | The comparison queries and the index test |
| `loader/src/load.ts` | Migration with verification |
| `loader/src/bench.ts` | Benchmark on both databases |
| `repro/` | Minimal standalone script for the index observation |
| `docs/` | Findings, and every query explained |

## Who this might help

- **Teams weighing a Postgres to SurrealDB move:** a worked, verified example including
  the places where behaviour differs (dates, decimals, graph paths).
- **Billing and telecom (BSS) engineers:** exact-decimal handling and an edge-based model
  of subscriptions.
- **Anyone learning SurrealQL:** the same questions written as joins and as graph
  paths, side by side, with plans to read.
- **Anyone benchmarking databases:** a small example of how connection overhead can
  dominate, and how to detect it with a baseline.

## Known limits

- Synthetic data, at most 300,000 usage events so far.
- SurrealDB ran on in-memory storage; Postgres ran on disk with its own caching.
- One machine, one client, default configuration on both.
- The Surreal Sync automatic import was not run as a baseline.
- Timings are indicative. Re-run on your own hardware before drawing conclusions.

## Licence

MIT, see `SrinivaS`.
