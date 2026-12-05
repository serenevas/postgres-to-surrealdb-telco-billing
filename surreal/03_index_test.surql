-- Does the contract_end index get used? Compare the plans below (IndexScan vs TableScan).
-- Variant A: bounds computed first into a parameter
LET $today = time::floor(time::now(), 1d); SELECT * FROM subscribes_to WHERE contract_end > $today AND contract_end < $today + 30d EXPLAIN FULL;
-- Variant B: literal datetimes (edit the dates to today and today + 30 days)
SELECT * FROM subscribes_to WHERE contract_end > d'2026-12-04T00:00:00Z' AND contract_end < d'2027-01-03T00:00:00Z' EXPLAIN FULL;
