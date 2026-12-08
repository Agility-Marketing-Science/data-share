/*
External tables over the client's files. One per feed, each in its own folder.
Run once with: bq query --project_id={{PROJECT_ID}} --use_legacy_sql=false < file.sql
Give an explicit schema (copy it from a sample file); autodetect lets a type change on
their side slip through. Filename must carry a date: {{FILE_PREFIX}}_YYYY-MM-DD....parquet
*/
CREATE OR REPLACE EXTERNAL TABLE `{{PROJECT_ID}}.{{CLIENT_DS}}_source.ext_{{FEED}}` (
	{{COLUMN_DDL}}
)
OPTIONS (
	format = 'PARQUET',
	uris = ['gs://{{BUCKET}}/{{CLIENT}}/{{FEED}}/{{FILE_PREFIX}}_*.parquet']
);

-- History table: source columns + load_date + source_file
CREATE TABLE IF NOT EXISTS `{{PROJECT_ID}}.{{CLIENT_DS}}.{{FEED}}_all` (
	{{COLUMN_DDL}},
	load_date DATE,
	source_file STRING
);

-- Latest-batch view (what the client and dashboards read)
CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{CLIENT_DS}}.{{FEED}}` AS
with latest_batch as (
	select max(source_file) as source_file
	from `{{PROJECT_ID}}.{{CLIENT_DS}}.{{FEED}}_all`
)
select a.*
from `{{PROJECT_ID}}.{{CLIENT_DS}}.{{FEED}}_all` as a
inner join latest_batch as lb on a.source_file = lb.source_file;
