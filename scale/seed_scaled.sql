-- Scaled synthetic dataset. WIPES all data in the telco tables and regenerates it.
--
-- Knobs (psql variables):
--   scale   multiplies the number of customers/accounts (base 200). Default 1.
--   events  usage events per subscription. Default 200.
--
-- Example (from the project root, Git Bash):
--   docker compose exec -T postgres psql -U postgres -d telco -v ON_ERROR_STOP=1 \
--     -v scale=10 -v events=100 -f - < scale/seed_scaled.sql
--
-- Rough sizes: accounts = 200*scale, subscriptions = 1.5 * accounts,
-- usage events = subscriptions * events, invoices = 3 * accounts.

\if :{?scale}
\else
  \set scale 1
\endif
\if :{?events}
\else
  \set events 200
\endif

\echo Scale :scale, events per subscription :events

SELECT setseed(0.42);

TRUNCATE invoice_line, invoice, usage_event, subscription, account, customer, offer
    RESTART IDENTITY CASCADE;

INSERT INTO offer (code, name, description, category, monthly_fee, data_gb) VALUES
 ('MOB-S',  'Mobile Starter',   'Entry mobile plan with limited data',        'mobile',    9.99,   5),
 ('MOB-M',  'Mobile Standard',  'Everyday mobile plan with generous data',    'mobile',   19.99,  30),
 ('MOB-L',  'Mobile Unlimited', 'Unlimited data and calls',                   'mobile',   34.99, NULL),
 ('BB-100', 'Broadband 100',    'Home broadband up to 100 Mbps',              'broadband',29.99, NULL),
 ('BB-500', 'Broadband 500',    'Home broadband up to 500 Mbps',              'broadband',49.99, NULL),
 ('BND-1',  'Home Bundle',      'Broadband 100 plus one mobile line',         'bundle',   44.99,  30),
 ('BND-2',  'Family Bundle',    'Broadband 500 plus three mobile lines',      'bundle',   79.99, NULL),
 ('SMB-1',  'Business Mobile',  'Mobile plan for small business teams',       'mobile',   24.99,  50);

INSERT INTO customer (name, email, segment, created_at)
SELECT 'Customer ' || g,
       'customer' || g || '@example.com',
       CASE WHEN random() < 0.85 THEN 'consumer' ELSE 'smb' END,
       now() - (random() * 1500 || ' days')::interval
FROM generate_series(1, 200 * :scale) AS g;

INSERT INTO account (customer_id, status, billing_cycle_day, currency)
SELECT customer_id,
       CASE WHEN random() < 0.92 THEN 'active' ELSE 'suspended' END,
       1 + floor(random() * 28)::int,
       'USD'
FROM customer;

-- Every account gets one subscription; about half get a second one.
-- MSISDNs stay unique and 7 digits wide while accounts < 900,000.
INSERT INTO subscription (account_id, offer_id, msisdn, start_date, contract_end)
SELECT a.account_id,
       1 + floor(random() * 8)::int,
       '+1555' || lpad((1000000 + a.account_id * 10)::text, 7, '0'),
       (current_date - (random() * 900)::int),
       (current_date + (random() * 400 - 40)::int)
FROM account a;

INSERT INTO subscription (account_id, offer_id, msisdn, start_date, contract_end)
SELECT a.account_id,
       1 + floor(random() * 8)::int,
       '+1555' || lpad((1000000 + a.account_id * 10 + 1)::text, 7, '0'),
       (current_date - (random() * 600)::int),
       (current_date + (random() * 400 - 40)::int)
FROM account a
WHERE a.account_id % 2 = 0;

INSERT INTO usage_event (subscription_id, event_ts, kind, quantity, unit, charge)
SELECT s.subscription_id,
       now() - (random() * 90 || ' days')::interval,
       k.kind,
       CASE k.kind WHEN 'voice' THEN round((random() * 30)::numeric, 3)
                   WHEN 'data'  THEN round((random() * 800)::numeric, 3)
                   ELSE 1 END,
       CASE k.kind WHEN 'voice' THEN 'min' WHEN 'data' THEN 'MB' ELSE 'msg' END,
       round((random() * 0.5)::numeric, 4)
FROM subscription s
CROSS JOIN LATERAL (
    SELECT (ARRAY['voice','data','sms'])[1 + floor(random() * 3)::int] AS kind
    FROM generate_series(1, :events)
) k;

INSERT INTO invoice (account_id, period_start, period_end, total, status)
SELECT a.account_id,
       (date_trunc('month', current_date) - (m || ' month')::interval)::date,
       (date_trunc('month', current_date) - ((m - 1) || ' month')::interval - interval '1 day')::date,
       0,
       CASE WHEN m = 1 THEN 'open' WHEN random() < 0.95 THEN 'paid' ELSE 'overdue' END
FROM account a, generate_series(1, 3) AS m;

INSERT INTO invoice_line (invoice_id, subscription_id, description, amount)
SELECT i.invoice_id, s.subscription_id, 'Monthly fee: ' || o.name, o.monthly_fee
FROM invoice i
JOIN subscription s ON s.account_id = i.account_id
JOIN offer o ON o.offer_id = s.offer_id;

UPDATE invoice i
SET total = t.sum_amount
FROM (SELECT invoice_id, sum(amount) AS sum_amount FROM invoice_line GROUP BY invoice_id) t
WHERE t.invoice_id = i.invoice_id;

-- Fresh statistics so the planner makes honest choices.
ANALYZE;

SELECT 'customer' AS tbl, count(*) FROM customer
UNION ALL SELECT 'account', count(*) FROM account
UNION ALL SELECT 'subscription', count(*) FROM subscription
UNION ALL SELECT 'usage_event', count(*) FROM usage_event
UNION ALL SELECT 'invoice', count(*) FROM invoice
UNION ALL SELECT 'invoice_line', count(*) FROM invoice_line;
