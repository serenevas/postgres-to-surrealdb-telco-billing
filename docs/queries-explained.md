# The queries, explained

This document explains every query used in the project: what business question it
answers, how it is written in PostgreSQL and in SurrealQL, and what we learned from
running it. Results quoted here were observed on the 300-subscription dataset unless
stated otherwise.

## 1. The business questions

The dataset is a small telecom billing system: customers own accounts, accounts hold
subscriptions to offers (plans and bundles), subscriptions generate usage events
(calls, data, texts), and accounts receive monthly invoices.

| Query | Business question | Why a telecom team asks it |
|---|---|---|
| Q1 | Which contracts end in the next 30 days? | Build a renewal or retention list before customers leave |
| Q2 | What did one subscription spend on calls, data and texts? | Explain a bill or review rating results for one line |
| Q3 | Which other accounts hold an offer that account 1 also holds? | A simple "similar customers" signal, the seed of offer recommendations |
| Q4 | How does the database find the Q1 rows? | Check that an index is used, which matters as data grows |

## 2. Housekeeping queries (checking our work)

These do not answer business questions; they prove the migration is right.

**Schema inspection (SurrealDB)**
```sql
USE NS telco DB billing;
INFO FOR DB;
INFO FOR TABLE invoice;
```
`INFO FOR DB` lists the tables; `INFO FOR TABLE` lists a table's fields and indexes.
We used them to confirm that the schema file loaded completely. They also showed
SurrealDB's normalisation of what we wrote (`IN` stored as `INSIDE`, optional fields
shown as `none | type`).

**Row counts and money totals (both databases)**
```sql
-- PostgreSQL
SELECT count(*) FROM usage_event;
SELECT sum(total) FROM invoice;
-- SurrealQL
SELECT count() AS n FROM usage_event GROUP ALL;
SELECT math::sum(total) AS s FROM invoice GROUP ALL;
```
The loader runs these on both sides and compares. `GROUP ALL` tells SurrealDB to
collapse the whole table into one summary row. Matching counts and totals are the
evidence that nothing was lost or altered in the migration. The scaled loader also
compares the grand total of usage charges.

## 3. Q1: contracts ending in the next 30 days

**PostgreSQL**
```sql
SELECT c.name, o.name AS offer, s.msisdn, s.contract_end
FROM subscription s
JOIN account a  USING (account_id)
JOIN customer c USING (customer_id)
JOIN offer o    USING (offer_id)
WHERE s.contract_end > current_date
  AND s.contract_end < current_date + 30;
```
Four tables are joined to turn IDs into names.

**SurrealQL**
```sql
SELECT in.customer.name AS customer, out.name AS offer, msisdn, contract_end
FROM subscribes_to
WHERE contract_end > time::floor(time::now(), 1d)
  AND contract_end < time::floor(time::now(), 1d) + 30d;
```
No joins. `subscribes_to` is an edge, so `in` is the account it starts from and `out`
is the offer it points to. Dot notation follows record links (`in.customer.name`
goes edge, account, customer, name).

**What we learned**
- First SurrealQL version returned 26 rows against Postgres's 25. Postgres compared
  dates and SurrealDB compared timestamps, so `now() + 30d` reached into the
  afternoon of day 30. Flooring "today" to midnight with `time::floor(..., 1d)`
  fixed it.
- The row count can also change between runs on different days, because "the next
  30 days" moves with the calendar.
- The shape of the plan depends on how the date bounds are written (section 7).

## 4. Q2: charges by kind for one subscription

```sql
-- PostgreSQL
SELECT kind, sum(charge) FROM usage_event WHERE subscription_id = 1 GROUP BY kind;
-- SurrealQL
SELECT kind, math::sum(charge) AS total FROM usage_event
WHERE subscription = subscribes_to:1 GROUP BY kind;
```
Both add up the charges per kind (voice, data, sms). `subscribes_to:1` is a record ID:
table name, colon, key. We kept the original Postgres ID as the key, so
`subscribes_to:1` is subscription 1.

**What we learned:** SurrealDB returned exact decimals (`16.0811dec`, `17.4301dec`,
`14.4013dec`). The `dec` suffix shows the arithmetic stayed in decimal, not floating
point. For billing that matters, which is why the schema declares money as `decimal`.

## 5. Q3: accounts that share an offer with account 1

```sql
-- SurrealQL
array::complement(
  array::distinct(account:1->subscribes_to->offer<-subscribes_to<-account),
  [account:1]
);
-- PostgreSQL
SELECT DISTINCT s2.account_id
FROM subscription s1
JOIN subscription s2 ON s2.offer_id = s1.offer_id
WHERE s1.account_id = 1 AND s2.account_id <> 1;
```
In SurrealQL the arrows read as a path: from account 1, follow `subscribes_to` out to
its offers, then follow `subscribes_to` backwards (`<-`) to every account holding
those offers. Postgres needs a self-join on the subscription table to do the same.

**What we learned:** the raw path expression returned 37 rows, including account 1
itself, with some accounts twice (one row per shared offer). That is how paths work:
one result per route. `array::distinct` removes duplicates and `array::complement`
removes account 1, leaving 35 accounts. The Postgres version needs the same
`DISTINCT` and the `<> 1` exclusion for the same reason.

## 6. Q4 and reading plans: EXPLAIN

A plan shows how the database intends to find rows. It is how you check that an index
is used.

```sql
-- SurrealDB
SELECT * FROM subscribes_to WHERE contract_end < d'2027-01-03T00:00:00Z' EXPLAIN FULL;
-- PostgreSQL
EXPLAIN ANALYZE SELECT ... ;
```
`EXPLAIN FULL` (SurrealDB) and `EXPLAIN ANALYZE` (PostgreSQL) both run the query and
report what actually happened, including row counts and elapsed time.

| Term | Meaning |
|---|---|
| `TableScan` / `Seq Scan` | Reads every row and filters. Fine on small tables, slow on large ones |
| `IndexScan` / `Index Scan` | Uses an index to jump to the matching rows |
| `Bitmap Index Scan` + `Bitmap Heap Scan` | PostgreSQL finds matching row locations in the index, then reads those table pages together |
| `Filter` | A step that discards rows that fail a condition after they were read |

## 7. The index test

```sql
-- Variant A: compute the bounds first, then compare
LET $today = time::floor(time::now(), 1d);
SELECT * FROM subscribes_to
WHERE contract_end > $today AND contract_end < $today + 30d EXPLAIN FULL;

-- Variant B: literal dates
SELECT * FROM subscribes_to
WHERE contract_end > d'2026-12-04T00:00:00Z'
  AND contract_end < d'2027-01-03T00:00:00Z' EXPLAIN FULL;
```
Purpose: find out why the Q1 filter did not use the `contract_end` index.

| Filter written as | Plan observed |
|---|---|
| `time::floor(time::now(), 1d)` inline in `WHERE` | `TableScan` + `Filter` |
| Bounds computed into `$today` first | `IndexScan` |
| Literal datetimes | `IndexScan` |

Conclusion for this version and query shape: compute time bounds into a parameter
instead of calling functions inline on an indexed field. PostgreSQL used its own
index with `current_date` in the filter, so the two databases behave differently here.

## 8. The benchmark queries (scaled dataset)

`npm run bench` runs these on both databases and reports median and p95 time.

| Case | What it tests |
|---|---|
| Q1 with bounds as a parameter | Index-friendly version of the renewal list |
| Q1 with the function inline | The version that lost its index in SurrealDB, to see the cost at scale |
| Q2 | One subscription's usage rolled up from a large table (index on subscription + time) |
| Q3 | The graph path against a relational self-join, which is the most telling comparison as data grows |

At 300 rows every query is far too fast to tell databases apart. The scaled run is
where plans and indexes start to matter.

## 9. Syntax cheat sheet (SurrealQL)

| Syntax | Meaning |
|---|---|
| `account:1` | Record ID: table `account`, key `1` |
| `->subscribes_to->offer` | Follow an edge forward, to offers |
| `<-subscribes_to<-account` | Follow an edge backwards, to accounts |
| `in` / `out` | The two ends of an edge record |
| `in.customer.name` | Follow record links with dots |
| `GROUP ALL` | Aggregate the whole table into one row |
| `LET $x = ...;` | Define a parameter for later statements |
| `30d`, `1d` | Duration literals |
| `d'2026-12-04T00:00:00Z'` | Datetime literal |
| `12.5dec` | Decimal literal |

**Practical note:** `surreal sql` reads piped input one line at a time, so keep every
statement on a single line when you run files through it.
