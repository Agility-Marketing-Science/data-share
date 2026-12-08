/*
Default outbound feed 1: conversion_details -> gs://{{BUCKET}}/agility/conversion_details/
Scheduled query: {{PROJECT_ID}}__agility__conversion_details (wired-method-217616, marketing-science SA)
One row per de-duplicated conversion of the chosen tag type, completed days only, each sent once.
Lines ending in '-- PSA' are dropped by render_feeds.sh when INCLUDE_PSA=0 (advertiser's visible_psa is false).
*/
DECLARE run_ts TIMESTAMP DEFAULT CURRENT_TIMESTAMP();
DECLARE gcs_uri STRING;
DECLARE row_count INT64;

-- 0. Tracking table: every row already sent
CREATE TABLE IF NOT EXISTS `{{PROJECT_ID}}.agility.conversion_details` (
	advertiser STRING,
	conversion_id STRING,
	conversion_time_utc TIMESTAMP,
	order_id STRING,
	psa_sample_assignment STRING,  -- PSA
	sent_at TIMESTAMP
);

-- 1. Hive-style GCS path for this run (timestamp in filename so same-day reruns don't overwrite)
SET gcs_uri = CONCAT(
	'gs://{{BUCKET}}/agility/conversion_details/',
	'year=', FORMAT_TIMESTAMP('%Y', run_ts), '/',
	'month=', FORMAT_TIMESTAMP('%m', run_ts), '/',
	'day=', FORMAT_TIMESTAMP('%d', run_ts), '/',
	'delta_', FORMAT_TIMESTAMP('%H%M%S', run_ts), '_*.parquet'
);

-- 2. Stage the delta: completed-day conversions not yet sent
-- (no upper lookback: late-arriving offline conversions still go out once they land)
CREATE TEMP TABLE delta AS
select
	t1.advertiser,
	t1.conversion_id,
	t1.conversion_time_utc,
	t1.order_id
	, case when t1.first_event_psa = 'false' or t1.last_event_psa = 'false' then 'treatment' else 'control' end as psa_sample_assignment  -- PSA
from `wired-method-217616.bi_prod.conversion_details` t1
left join `{{PROJECT_ID}}.agility.conversion_details` t2
	on t1.conversion_id = t2.conversion_id
where t1.advertiser_id in ({{ADVERTISER_IDS}})  -- e.g. 'abc1234', 'def5678'
	and t1.tracking_tag_type = '{{TAG_TYPE}}'  -- default 'Purchase Complete'
	and ifnull(t1.dedup_flag, 1) = 1
	and t1.conversion_time_utc >= timestamp('{{START_DATE}}')
	and date(t1.conversion_time_utc) < current_date()  -- today's conversions go out tomorrow
	and t2.conversion_id is null
;

SET row_count = (SELECT COUNT(*) FROM delta);

IF row_count > 0 THEN
	-- 3. Export this batch to GCS
	EXECUTE IMMEDIATE FORMAT("""
		EXPORT DATA OPTIONS(
			uri='%s',
			format='PARQUET',
			compression='SNAPPY',
			overwrite=false
		) AS
		SELECT * FROM delta
	""", gcs_uri);

	-- 4. Record as sent (only reached if the export succeeded)
	INSERT INTO `{{PROJECT_ID}}.agility.conversion_details`
	SELECT *, run_ts AS sent_at FROM delta;
END IF;

SELECT row_count AS rows_exported, gcs_uri;
