-- Synthetic telecom billing dataset (no client data).
-- Deliberately normalised, the way a billing system would store it.

CREATE TABLE customer (
    customer_id  SERIAL PRIMARY KEY,
    name         TEXT NOT NULL,
    email        TEXT NOT NULL UNIQUE,
    segment      TEXT NOT NULL CHECK (segment IN ('consumer', 'smb')),
    created_at   TIMESTAMPTZ NOT NULL
);

CREATE TABLE account (
    account_id        SERIAL PRIMARY KEY,
    customer_id       INT NOT NULL REFERENCES customer(customer_id),
    status            TEXT NOT NULL CHECK (status IN ('active', 'suspended', 'closed')),
    billing_cycle_day INT NOT NULL CHECK (billing_cycle_day BETWEEN 1 AND 28),
    currency          CHAR(3) NOT NULL
);

CREATE TABLE offer (
    offer_id     SERIAL PRIMARY KEY,
    code         TEXT NOT NULL UNIQUE,
    name         TEXT NOT NULL,
    description  TEXT NOT NULL,
    category     TEXT NOT NULL CHECK (category IN ('mobile', 'broadband', 'bundle')),
    monthly_fee  NUMERIC(8,2) NOT NULL,
    data_gb      INT
);

CREATE TABLE subscription (
    subscription_id SERIAL PRIMARY KEY,
    account_id      INT NOT NULL REFERENCES account(account_id),
    offer_id        INT NOT NULL REFERENCES offer(offer_id),
    msisdn          TEXT NOT NULL UNIQUE,
    start_date      DATE NOT NULL,
    end_date        DATE,
    contract_end    DATE
);

CREATE TABLE usage_event (
    event_id        BIGSERIAL PRIMARY KEY,
    subscription_id INT NOT NULL REFERENCES subscription(subscription_id),
    event_ts        TIMESTAMPTZ NOT NULL,
    kind            TEXT NOT NULL CHECK (kind IN ('voice', 'data', 'sms')),
    quantity        NUMERIC(12,3) NOT NULL,
    unit            TEXT NOT NULL,
    charge          NUMERIC(10,4) NOT NULL
);
CREATE INDEX usage_event_sub_ts ON usage_event (subscription_id, event_ts);

CREATE TABLE invoice (
    invoice_id   SERIAL PRIMARY KEY,
    account_id   INT NOT NULL REFERENCES account(account_id),
    period_start DATE NOT NULL,
    period_end   DATE NOT NULL,
    total        NUMERIC(10,2) NOT NULL,
    status       TEXT NOT NULL CHECK (status IN ('open', 'paid', 'overdue'))
);

CREATE TABLE invoice_line (
    line_id         SERIAL PRIMARY KEY,
    invoice_id      INT NOT NULL REFERENCES invoice(invoice_id),
    subscription_id INT REFERENCES subscription(subscription_id),
    description     TEXT NOT NULL,
    amount          NUMERIC(10,2) NOT NULL
);
