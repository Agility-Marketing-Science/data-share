/*
description: "Daily append of new {{CLIENT_NAME}} files from GCS"
Scheduled query name: {{CLIENT_DS}}_daily_load, lives in {{PROJECT_ID}}, failure email on.
Loads EVERY file not yet loaded (not just the newest),
so two drops between runs are both picked up. Repeat the block per feed.
*/
declare missing_feeds array<string> default [];
declare new_files int64;

-- ===== {{FEED}} (repeat this block per feed) =====
set new_files = (
	select count(distinct e._FILE_NAME)
	from `{{PROJECT_ID}}.{{CLIENT_DS}}_source.ext_{{FEED}}` as e
	where e._FILE_NAME not in (select distinct source_file from `{{PROJECT_ID}}.{{CLIENT_DS}}.{{FEED}}_all` where source_file is not null)
);

if new_files > 0 then
	-- fail rather than load a file whose date we can't read
	if exists (
		select 1 from `{{PROJECT_ID}}.{{CLIENT_DS}}_source.ext_{{FEED}}` as e
		where e._FILE_NAME not in (select distinct source_file from `{{PROJECT_ID}}.{{CLIENT_DS}}.{{FEED}}_all` where source_file is not null)
			and safe.parse_date('%Y-%m-%d', regexp_extract(e._FILE_NAME, r'_(\d{4}-\d{2}-\d{2})')) is null
	) then
		raise using message = '{{FEED}}: a new file has no parseable YYYY-MM-DD in its name';
	end if;

	insert into `{{PROJECT_ID}}.{{CLIENT_DS}}.{{FEED}}_all` (
		{{COLUMN_LIST}}, load_date, source_file
	)
	select
		{{SELECT_LIST}},  -- cast here where the history type differs, e.g. cast(e.REVENUE as NUMERIC)
		parse_date('%Y-%m-%d', regexp_extract(e._FILE_NAME, r'_(\d{4}-\d{2}-\d{2})')) as load_date,
		e._FILE_NAME as source_file
	from `{{PROJECT_ID}}.{{CLIENT_DS}}_source.ext_{{FEED}}` as e
	where e._FILE_NAME not in (select distinct source_file from `{{PROJECT_ID}}.{{CLIENT_DS}}.{{FEED}}_all` where source_file is not null);
else
	set missing_feeds = array_concat(missing_feeds, ['{{FEED}}']);
end if;
-- ===== end {{FEED}} =====

-- Fail loudly (triggers failure email) if a feed had no new file
if array_length(missing_feeds) > 0 then
	raise using message = format('{{CLIENT_NAME}} daily load: no new file for [%s]', array_to_string(missing_feeds, ', '));
end if;
