/*
Outbound feed: {{TABLE}} -> gs://{{BUCKET}}/agility/{{TABLE}}/
Scheduled query name: {{PROJECT_ID}}__agility__{{TABLE}}
Lives in wired-method-217616, runs as marketing-science SA.
Pattern: stage rows not yet sent -> EXPORT parquet -> record them as sent.
Fill in {{PLACEHOLDERS}}, the tracking-table columns, and the delta SELECT.
*/
DECLARE run_ts TIMESTAMP DEFAULT CURRENT_TIMESTAMP();
DECLARE gcs_uri STRING;
DECLARE row_count INT64;

-- 0. Tracking table: one row per row already sent. Columns = delta columns + sent_at.
CREATE TABLE IF NOT EXISTS `{{PROJECT_ID}}.agility.{{TABLE}}` (
	{{COLUMN_DDL}},
	sent_at TIMESTAMP
);

-- 1. Hive-style GCS path for this run (timestamp in filename so same-day reruns don't overwrite)
SET gcs_uri = CONCAT(
	'gs://{{BUCKET}}/agility/{{TABLE}}/',
	'year=', FORMAT_TIMESTAMP('%Y', run_ts), '/',
	'month=', FORMAT_TIMESTAMP('%m', run_ts), '/',
	'day=', FORMAT_TIMESTAMP('%d', run_ts), '/',
	'delta_', FORMAT_TIMESTAMP('%H%M%S', run_ts), '_*.parquet'
);

-- 2. Stage the delta: completed days only, anti-joined on the feed's natural key
CREATE TEMP TABLE delta AS
with source as (
	{{SOURCE_SELECT}}  -- filter on advertiser_id = '{{ADVERTISER_ID}}' and date(...) < current_date()
)
select s.*
from source s
left join `{{PROJECT_ID}}.agility.{{TABLE}}` t
	on {{KEY_JOIN}}  -- e.g. s.conversion_id = t.conversion_id
where t.{{KEY_COLUMN}} is null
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
	INSERT INTO `{{PROJECT_ID}}.agility.{{TABLE}}`
	SELECT *, run_ts AS sent_at FROM delta;
END IF;

SELECT row_count AS rows_exported, gcs_uri;
