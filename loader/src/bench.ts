// Runs the same business queries on Postgres and SurrealDB and reports timings.
//
// Usage: npm run bench        (RUNS=30 npm run bench for more repetitions)
//
// Read the numbers carefully:
//  * Times are wall-clock per query as seen by this script, so they include the
//    network hop to Docker and result decoding in each driver.
//  * Each query gets a few warm-up runs first; we report median and p95.
//  * Row counts are compared so you know both databases answered the same question.
//  * Compare shapes and orders of magnitude, not small differences.

import pg from "pg";
import { RecordId, Surreal } from "surrealdb";

const PG_URL = process.env.PG_URL ?? "postgres://postgres:postgres@127.0.0.1:55432/telco";
const SURREAL_URL = process.env.SURREAL_URL ?? "ws://127.0.0.1:8000";
const RUNS = Number(process.env.RUNS ?? 20);
const WARMUP = 3;

type Case = {
  name: string;
  pg?: () => Promise<number>; // returns row count
  surreal: () => Promise<number>;
};

const median = (xs: number[]) => [...xs].sort((a, b) => a - b)[Math.floor(xs.length / 2)];
const p95 = (xs: number[]) => [...xs].sort((a, b) => a - b)[Math.min(xs.length - 1, Math.floor(xs.length * 0.95))];

async function time(fn: () => Promise<number>) {
  let rows = 0;
  for (let i = 0; i < WARMUP; i++) rows = await fn();
  const samples: number[] = [];
  for (let i = 0; i < RUNS; i++) {
    const t0 = performance.now();
    rows = await fn();
    samples.push(performance.now() - t0);
  }
  return { rows, med: median(samples), p95: p95(samples) };
}

const fmt = (n?: number) => (n === undefined ? "-" : n.toFixed(2));

async function main() {
  const pgc = new pg.Client({ connectionString: PG_URL });
  await pgc.connect();
  const db = new Surreal();
  await db.connect(SURREAL_URL, {
    namespace: "telco",
    database: "billing",
    authentication: { username: "root", password: "root" },
  });

  // Last statement's result of a SurrealDB query
  const surrealRows = async (sql: string, vars?: Record<string, unknown>) => {
    const res = await db.query<any[]>(sql, vars);
    const last = res[res.length - 1];
    return Array.isArray(last) ? last.length : 0;
  };

  const sub1 = new RecordId("subscribes_to", 1);

  const cases: Case[] = [
    {
      // Measures the fixed cost of one round trip with no real work. Subtract it
      // mentally from the other rows before comparing databases.
      name: "Baseline: trivial query (round-trip overhead)",
      pg: async () => ((await pgc.query("SELECT 1")).rowCount ?? 0),
      surreal: async () => {
        await db.query("RETURN 1");
        return 1;
      },
    },
    {
      name: "Q1 contracts ending in 30 days (bounds as parameter)",
      pg: async () =>
        (
          await pgc.query(
            `SELECT c.name, o.name AS offer, s.msisdn, s.contract_end
             FROM subscription s
             JOIN account a USING (account_id)
             JOIN customer c USING (customer_id)
             JOIN offer o USING (offer_id)
             WHERE s.contract_end > current_date AND s.contract_end < current_date + 30`,
          )
        ).rowCount ?? 0,
      surreal: () =>
        surrealRows(
          `LET $today = time::floor(time::now(), 1d);
           SELECT in.customer.name AS customer, out.name AS offer, msisdn, contract_end
           FROM subscribes_to
           WHERE contract_end > $today AND contract_end < $today + 30d`,
        ),
    },
    {
      name: "Q1 same, function called inline in WHERE",
      surreal: () =>
        surrealRows(
          `SELECT in.customer.name AS customer, out.name AS offer, msisdn, contract_end
           FROM subscribes_to
           WHERE contract_end > time::floor(time::now(), 1d)
             AND contract_end < time::floor(time::now(), 1d) + 30d`,
        ),
    },
    {
      name: "Q2 usage charges by kind, one subscription",
      pg: async () =>
        (await pgc.query("SELECT kind, sum(charge) AS total FROM usage_event WHERE subscription_id = 1 GROUP BY kind"))
          .rowCount ?? 0,
      surreal: () =>
        surrealRows("SELECT kind, math::sum(charge) AS total FROM usage_event WHERE subscription = $sub GROUP BY kind", {
          sub: sub1,
        }),
    },
    {
      name: "Q3 other accounts sharing an offer with account 1",
      pg: async () =>
        (
          await pgc.query(
            `SELECT DISTINCT s2.account_id
             FROM subscription s1
             JOIN subscription s2 ON s2.offer_id = s1.offer_id
             WHERE s1.account_id = 1 AND s2.account_id <> 1`,
          )
        ).rowCount ?? 0,
      surreal: () =>
        surrealRows(
          "RETURN array::complement(array::distinct(account:1->subscribes_to->offer<-subscribes_to<-account), [account:1])",
        ),
    },
  ];

  console.log(`Runs per query: ${RUNS} (after ${WARMUP} warm-ups). Times in ms.\n`);
  const header = ["query", "pg rows", "sdb rows", "pg med", "pg p95", "sdb med", "sdb p95", "rows match"];
  console.log(header.join(" | "));
  for (const c of cases) {
    const p = c.pg ? await time(c.pg) : undefined;
    const s = await time(c.surreal);
    const match = p ? (p.rows === s.rows ? "yes" : "NO") : "-";
    console.log(
      [c.name, p?.rows ?? "-", s.rows, fmt(p?.med), fmt(p?.p95), fmt(s.med), fmt(s.p95), match].join(" | "),
    );
  }

  await db.close();
  await pgc.end();
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
