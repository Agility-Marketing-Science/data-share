/*
Default outbound feed 2: spend_by_adgroup -> gs://{{BUCKET}}/agility/spend_by_adgroup/
Scheduled query: {{PROJECT_ID}}__agility__spend_by_adgroup (wired-method-217616, marketing-science SA)
Trade Desk spend (USD) per day, campaign and ad group. Day D is sent once, on D+1 at 12:00 UTC, and only
after the advertiser's impressions have loaded through hour 23 of D (see the guard in step 1).
PSA (control) spend is left out, per the warehouse's spend definition.
*/
DECLARE run_ts TIMESTAMP DEFAULT CURRENT_TIMESTAMP();
DECLARE gcs_uri STRING;
DECLARE row_count INT64;
DECLARE from_date DATE;
DECLARE to_date DATE;

-- 0. Tracking table: every row already sent
CREATE TABLE IF NOT EXISTS `{{PROJECT_ID}}.agility.spend_by_adgroup` (
	spend_date_utc DATE,
	campaign_id STRING,
	campaign_name STRING,
	adgroup_id STRING,
	adgroup_name STRING,
	spend FLOAT64,
	sent_at TIMESTAMP
);

-- Only scan days after the last one sent (completed days aren't revised); the first run backfills from START_DATE
SET from_date = COALESCE(
	(SELECT DATE_ADD(MAX(spend_date_utc), INTERVAL 1 DAY) FROM `{{PROJECT_ID}}.agility.spend_by_adgroup`),
	DATE '{{START_DATE}}'
);

-- Last complete day. The loader writes hourly files in hour order, in batches at ~02, 10 and 18 UTC;
-- usually D is complete by D+1 02:06, but it has slipped to the 10:00 batch. A day counts as complete
-- once the advertiser has rows at or after 23:00 on it.
SET to_date = LEAST(
	DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY),
	COALESCE(
		(SELECT DATE(TIMESTAMP_SUB(MAX(i.log_entry_time), INTERVAL 23 HOUR))
		FROM `wired-method-217616.reds_s3.impressions_all` i
		WHERE i.advertiser_id IN ({{ADVERTISER_IDS}})
			AND i.log_entry_time >= TIMESTAMP(DATE_SUB(CURRENT_DATE(), INTERVAL 3 DAY))),
		DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY)  -- no recent spend: nothing to wait for
	)
);

-- 1. Hive-style GCS path for this run (timestamp in filename so same-day reruns don't overwrite)
SET gcs_uri = CONCAT(
	'gs://{{BUCKET}}/agility/spend_by_adgroup/',
	'year=', FORMAT_TIMESTAMP('%Y', run_ts), '/',
	'month=', FORMAT_TIMESTAMP('%m', run_ts), '/',
	'day=', FORMAT_TIMESTAMP('%d', run_ts), '/',
	'delta_', FORMAT_TIMESTAMP('%H%M%S', run_ts), '_*.parquet'
);

-- 2. Stage the delta
CREATE TEMP TABLE delta AS
with spend as (
	select
		date(i.log_entry_time) as spend_date_utc,
		i.campaign_id,
		i.ad_group_id as adgroup_id,
		sum(i.advertiser_cost_in_us_dollars) as spend
	from `wired-method-217616.reds_s3.impressions_all` i
	left join `wired-method-217616.marketing_science_utility.audience_info` a
		on i.audience_id = a.audience_id
	where i.advertiser_id in ({{ADVERTISER_IDS}})  -- e.g. 'abc1234', 'def5678'
		and i.log_entry_time >= timestamp(from_date)
		and date(i.log_entry_time) <= to_date  -- complete days only; a sent day is never revised
		and a.psa is not true  -- exclude PSA spend; keeps psa = false or null
	group by 1, 2, 3
)
select
	s.spend_date_utc,
	s.campaign_id,
	c.campaign_name,
	s.adgroup_id,
	g.ad_group_name as adgroup_name,
	s.spend
from spend s
left join `wired-method-217616.reds_s3.campaign` c
	on s.campaign_id = c.campaign_id
left join `wired-method-217616.reds_s3.ad_group` g
	on s.adgroup_id = g.ad_group_id
left join `{{PROJECT_ID}}.agility.spend_by_adgroup` t
	on s.spend_date_utc = t.spend_date_utc
	and s.adgroup_id = t.adgroup_id
where t.adgroup_id is null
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
	INSERT INTO `{{PROJECT_ID}}.agility.spend_by_adgroup`
	SELECT *, run_ts AS sent_at FROM delta;
END IF;

SELECT row_count AS rows_exported, gcs_uri;
