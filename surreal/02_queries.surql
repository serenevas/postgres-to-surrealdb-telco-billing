-- Q1. Contracts ending in the next 30 days (date-aligned to match Postgres)
SELECT in.customer.name AS customer, out.name AS offer, msisdn, contract_end FROM subscribes_to WHERE contract_end > time::floor(time::now(), 1d) AND contract_end < time::floor(time::now(), 1d) + 30d;
-- Q2. Usage charges by kind for one subscription
SELECT kind, math::sum(charge) AS total FROM usage_event WHERE subscription = subscribes_to:1 GROUP BY kind;
-- Q3. Other accounts sharing an offer with account 1, deduplicated
array::complement(array::distinct(account:1->subscribes_to->offer<-subscribes_to<-account), [account:1]);
-- Q4. Plan for the same filter as Q1
SELECT * FROM subscribes_to WHERE contract_end > time::floor(time::now(), 1d) AND contract_end < time::floor(time::now(), 1d) + 30d EXPLAIN FULL;
-- NOTE: surreal sql reads piped input line by line, so keep each statement on one line.
