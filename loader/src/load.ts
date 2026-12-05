// Loads the Postgres telco dataset into the hand-modelled SurrealDB schema.
// Legacy Postgres IDs are kept as record IDs (customer:1, account:1, ...).
//
// Usage: npm run load        (set PG_URL / SURREAL_URL to override defaults)

import pg from "pg";
import { Decimal, RecordId, Surreal } from "surrealdb";

const PG_URL = process.env.PG_URL ?? "postgres://postgres:postgres@localhost:55432/telco";
const SURREAL_URL = process.env.SURREAL_URL ?? "http://localhost:8000";
const CHUNK = Number(process.env.CHUNK ?? 1000);

// Postgres DATE (OID 1082) arrives as a string; parse as UTC midnight so the
// day never shifts with the machine's time zone.
pg.types.setTypeParser(1082, (v: string) => new Date(`${v}T00:00:00Z`));

type Row = Record<string, any>;
const dec = (v: string | number) => new Decimal(String(v));

async function main() {
  const pgc = new pg.Client({ connectionString: PG_URL });
  await pgc.connect();

  const db = new Surreal();
  await db.connect(SURREAL_URL, {
    namespace: "telco",
    database: "billing",
    authentication: { username: "root", password: "root" },
  });

  const q = async <T extends Row>(sql: string): Promise<T[]> => (await pgc.query(sql)).rows;

  // Insert in chunks so one query never carries 60,000 rows.
  async function insertChunked(table: string, rows: Row[], relation = false) {
    const verb = relation ? "INSERT RELATION INTO" : "INSERT INTO";
    for (let i = 0; i < rows.length; i += CHUNK) {
      await db.query(`${verb} ${table} $rows`, { rows: rows.slice(i, i + CHUNK) });
    }
    console.log(`  ${table}: ${rows.length} rows`);
  }

  console.log("Clearing target tables...");
  await db.query("DELETE invoice; DELETE usage_event; DELETE subscribes_to; DELETE offer; DELETE account; DELETE customer;");

  console.log("Loading...");

  await insertChunked(
    "customer",
    (await q("SELECT * FROM customer ORDER BY customer_id")).map((r) => ({
      id: new RecordId("customer", r.customer_id),
      name: r.name,
      email: r.email,
      segment: r.segment,
      created_at: r.created_at,
    })),
  );

  await insertChunked(
    "account",
    (await q("SELECT * FROM account ORDER BY account_id")).map((r) => ({
      id: new RecordId("account", r.account_id),
      customer: new RecordId("customer", r.customer_id),
      status: r.status,
      billing_cycle_day: r.billing_cycle_day,
      currency: r.currency,
    })),
  );

  await insertChunked(
    "offer",
    (await q("SELECT * FROM offer ORDER BY offer_id")).map((r) => ({
      id: new RecordId("offer", r.offer_id),
      code: r.code,
      name: r.name,
      description: r.description,
      category: r.category,
      monthly_fee: dec(r.monthly_fee),
      ...(r.data_gb !== null && { data_gb: r.data_gb }),
    })),
  );

  // subscription -> edge account -> offer, keeping the legacy subscription_id
  await insertChunked(
    "subscribes_to",
    (await q("SELECT * FROM subscription ORDER BY subscription_id")).map((r) => ({
      id: new RecordId("subscribes_to", r.subscription_id),
      in: new RecordId("account", r.account_id),
      out: new RecordId("offer", r.offer_id),
      msisdn: r.msisdn,
      start_date: r.start_date,
      ...(r.end_date !== null && { end_date: r.end_date }),
      ...(r.contract_end !== null && { contract_end: r.contract_end }),
    })),
    true,
  );

  // usage_event can be millions of rows: read it page by page (keyset pagination)
  // so memory stays flat, and write each page straight to SurrealDB.
  {
    let last = 0;
    let total = 0;
    const PAGE = 5000;
    for (;;) {
      const rows = (
        await pgc.query("SELECT * FROM usage_event WHERE event_id > $1 ORDER BY event_id LIMIT $2", [last, PAGE])
      ).rows;
      if (rows.length === 0) break;
      const docs = rows.map((r) => ({
        id: new RecordId("usage_event", Number(r.event_id)),
        subscription: new RecordId("subscribes_to", r.subscription_id),
        event_ts: r.event_ts,
        kind: r.kind,
        quantity: dec(r.quantity),
        unit: r.unit,
        charge: dec(r.charge),
      }));
      for (let i = 0; i < docs.length; i += CHUNK) {
        await db.query("INSERT INTO usage_event $rows", { rows: docs.slice(i, i + CHUNK) });
      }
      last = Number(rows[rows.length - 1].event_id);
      total += rows.length;
      if (total % 50000 < PAGE) console.log(`  usage_event: ${total} rows so far...`);
    }
    console.log(`  usage_event: ${total} rows`);
  }

  // Invoice lines are embedded in their invoice.
  const lines = await q("SELECT * FROM invoice_line ORDER BY line_id");
  const linesByInvoice = new Map<number, Row[]>();
  for (const l of lines) {
    const list = linesByInvoice.get(l.invoice_id) ?? [];
    list.push({
      description: l.description,
      amount: dec(l.amount),
      ...(l.subscription_id !== null && { subscription: new RecordId("subscribes_to", l.subscription_id) }),
    });
    linesByInvoice.set(l.invoice_id, list);
  }
  await insertChunked(
    "invoice",
    (await q("SELECT * FROM invoice ORDER BY invoice_id")).map((r) => ({
      id: new RecordId("invoice", r.invoice_id),
      account: new RecordId("account", r.account_id),
      period_start: r.period_start,
      period_end: r.period_end,
      total: dec(r.total),
      status: r.status,
      lines: linesByInvoice.get(r.invoice_id) ?? [],
    })),
  );

  // ---- Verification: row counts and money totals must match Postgres ----
  console.log("\nVerifying...");
  const checks: Array<[string, string, string]> = [
    ["customer", "SELECT count(*)::int AS n FROM customer", "SELECT count() AS n FROM customer GROUP ALL"],
    ["account", "SELECT count(*)::int AS n FROM account", "SELECT count() AS n FROM account GROUP ALL"],
    ["offer", "SELECT count(*)::int AS n FROM offer", "SELECT count() AS n FROM offer GROUP ALL"],
    ["subscription", "SELECT count(*)::int AS n FROM subscription", "SELECT count() AS n FROM subscribes_to GROUP ALL"],
    ["usage_event", "SELECT count(*)::int AS n FROM usage_event", "SELECT count() AS n FROM usage_event GROUP ALL"],
    ["invoice", "SELECT count(*)::int AS n FROM invoice", "SELECT count() AS n FROM invoice GROUP ALL"],
  ];
  let failed = false;
  for (const [name, pgSql, sSql] of checks) {
    const pgN = Number((await q(pgSql))[0].n);
    const [res] = await db.query<[Row[]]>(sSql);
    const sN = Number(res[0]?.n ?? 0);
    const ok = pgN === sN;
    failed ||= !ok;
    console.log(`  ${ok ? "OK  " : "FAIL"} ${name}: postgres=${pgN} surreal=${sN}`);
  }

  const pgSum = String((await q("SELECT sum(total) AS s FROM invoice"))[0].s);
  const [sumRes] = await db.query<[Row[]]>("SELECT math::sum(total) AS s FROM invoice GROUP ALL");
  const sSum = String(sumRes[0]?.s ?? "0");
  const sumOk = Number(pgSum) === Number(sSum);
  failed ||= !sumOk;
  console.log(`  ${sumOk ? "OK  " : "FAIL"} invoice total: postgres=${pgSum} surreal=${sSum}`);

  const pgUsage = String((await q("SELECT sum(charge) AS s FROM usage_event"))[0].s);
  const [usageRes] = await db.query<[Row[]]>("SELECT math::sum(charge) AS s FROM usage_event GROUP ALL");
  const sUsage = String(usageRes[0]?.s ?? "0");
  const usageOk = Number(pgUsage).toFixed(4) === Number(sUsage).toFixed(4);
  failed ||= !usageOk;
  console.log(`  ${usageOk ? "OK  " : "FAIL"} usage charge total: postgres=${pgUsage} surreal=${sUsage}`);

  await db.close();
  await pgc.end();
  if (failed) {
    console.error("\nVerification failed.");
    process.exit(1);
  }
  console.log("\nLoad verified.");
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
