-- Minimal, self-contained repro for an index-planning observation.
-- STATUS: written but NOT yet run. Run it on a clean container and fix any syntax
-- problems before sharing. Keep each statement on one line if piping through `surreal sql`.
--
-- Question: with an index on contract_end, why does the planner use IndexScan when the
-- bounds are a parameter or literals, but TableScan when they come from a function
-- call (time::floor(time::now(), 1d)) inside WHERE?

DEFINE NAMESPACE IF NOT EXISTS repro; USE NS repro; DEFINE DATABASE IF NOT EXISTS t; USE DB t;
REMOVE TABLE IF EXISTS contract;
DEFINE TABLE contract SCHEMAFULL;
DEFINE FIELD contract_end ON TABLE contract TYPE datetime;
DEFINE INDEX contract_end_idx ON TABLE contract FIELDS contract_end;

-- 5,000 rows spread over roughly 200 days around now
FOR $i IN 0..5000 { CREATE contract SET contract_end = time::floor(time::now(), 1d) + <duration> string::concat(($i % 200) - 20, "d"); };

-- A: bounds computed inline with a function call
SELECT * FROM contract WHERE contract_end > time::floor(time::now(), 1d) AND contract_end < time::floor(time::now(), 1d) + 30d EXPLAIN FULL;

-- B: bounds computed first into a parameter
LET $today = time::floor(time::now(), 1d); SELECT * FROM contract WHERE contract_end > $today AND contract_end < $today + 30d EXPLAIN FULL;
