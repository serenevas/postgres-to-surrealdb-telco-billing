-- Hand-modelled SurrealQL schema (SurrealDB 4.x syntax per the docs).
-- NOT yet run against a server: load it, fix anything the engine rejects,
-- and record what you changed in docs/decisions.md.
--
-- Modelling decisions (see README for the reasoning):
--   * Legacy Postgres IDs are kept as record IDs: customer:1, account:1, ...
--   * subscription becomes a graph edge: account -> subscribes_to -> offer
--   * invoice_line is embedded in invoice (always read together)
--   * money uses decimal so billing arithmetic stays exact

DEFINE NAMESPACE IF NOT EXISTS telco;
USE NS telco;
DEFINE DATABASE IF NOT EXISTS billing;
USE DB billing;

-- ---------- customer ----------
DEFINE TABLE customer SCHEMAFULL;
DEFINE FIELD name       ON TABLE customer TYPE string;
DEFINE FIELD email      ON TABLE customer TYPE string;
DEFINE FIELD segment    ON TABLE customer TYPE string ASSERT $value IN ['consumer', 'smb'];
DEFINE FIELD created_at ON TABLE customer TYPE datetime;
DEFINE INDEX customer_email ON TABLE customer FIELDS email UNIQUE;

-- ---------- account ----------
DEFINE TABLE account SCHEMAFULL;
DEFINE FIELD customer          ON TABLE account TYPE record<customer>;
DEFINE FIELD status            ON TABLE account TYPE string ASSERT $value IN ['active', 'suspended', 'closed'];
DEFINE FIELD billing_cycle_day ON TABLE account TYPE int ASSERT $value IN 1..=28;
DEFINE FIELD currency          ON TABLE account TYPE string;
DEFINE INDEX account_customer ON TABLE account FIELDS customer;

-- ---------- offer ----------
DEFINE TABLE offer SCHEMAFULL;
DEFINE FIELD code        ON TABLE offer TYPE string;
DEFINE FIELD name        ON TABLE offer TYPE string;
DEFINE FIELD description ON TABLE offer TYPE string;
DEFINE FIELD category    ON TABLE offer TYPE string ASSERT $value IN ['mobile', 'broadband', 'bundle'];
DEFINE FIELD monthly_fee ON TABLE offer TYPE decimal;
DEFINE FIELD data_gb     ON TABLE offer TYPE option<int>;
DEFINE INDEX offer_code ON TABLE offer FIELDS code UNIQUE;

-- ---------- subscription: an edge from account to offer ----------
DEFINE TABLE subscribes_to TYPE RELATION IN account OUT offer SCHEMAFULL;
DEFINE FIELD msisdn       ON TABLE subscribes_to TYPE string;
DEFINE FIELD start_date   ON TABLE subscribes_to TYPE datetime;
DEFINE FIELD end_date     ON TABLE subscribes_to TYPE option<datetime>;
DEFINE FIELD contract_end ON TABLE subscribes_to TYPE option<datetime>;
DEFINE INDEX subscribes_msisdn ON TABLE subscribes_to FIELDS msisdn UNIQUE;
DEFINE INDEX subscribes_contract_end ON TABLE subscribes_to FIELDS contract_end;

-- ---------- usage_event: high volume, links to the subscription edge ----------
DEFINE TABLE usage_event SCHEMAFULL;
DEFINE FIELD subscription ON TABLE usage_event TYPE record<subscribes_to>;
DEFINE FIELD event_ts     ON TABLE usage_event TYPE datetime;
DEFINE FIELD kind         ON TABLE usage_event TYPE string ASSERT $value IN ['voice', 'data', 'sms'];
DEFINE FIELD quantity     ON TABLE usage_event TYPE decimal;
DEFINE FIELD unit         ON TABLE usage_event TYPE string;
DEFINE FIELD charge       ON TABLE usage_event TYPE decimal;
DEFINE INDEX usage_sub_ts ON TABLE usage_event FIELDS subscription, event_ts;

-- ---------- invoice with embedded lines ----------
DEFINE TABLE invoice SCHEMAFULL;
DEFINE FIELD account      ON TABLE invoice TYPE record<account>;
DEFINE FIELD period_start ON TABLE invoice TYPE datetime;
DEFINE FIELD period_end   ON TABLE invoice TYPE datetime;
DEFINE FIELD total        ON TABLE invoice TYPE decimal;
DEFINE FIELD status       ON TABLE invoice TYPE string ASSERT $value IN ['open', 'paid', 'overdue'];
DEFINE FIELD lines        ON TABLE invoice TYPE array<object>;
DEFINE FIELD lines.*.description  ON TABLE invoice TYPE string;
DEFINE FIELD lines.*.amount       ON TABLE invoice TYPE decimal;
DEFINE FIELD lines.*.subscription ON TABLE invoice TYPE option<record<subscribes_to>>;
DEFINE INDEX invoice_account ON TABLE invoice FIELDS account;

-- Phase 2 (verify syntax in the 4.x docs before adding):
--   * full-text index on offer.name / offer.description
--   * vector field + HNSW index on offer for similarity search
