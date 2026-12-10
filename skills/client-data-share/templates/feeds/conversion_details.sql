declare from_date date default '{{PREVIEW_FROM}}';  -- window for manual runs and previews;
declare to_date date default '{{PREVIEW_TO}}';      -- production sets both itself
-- key: conversion_id
-- from: lookback 10
-- to: yesterday
-- schedule: every day 12:00
--
-- One row per de-duplicated conversion of one tag type. The first production run sends everything
-- from START_DATE (the seed); after that each run looks back 10 days (the reporting lookback), so a conversion that lands
-- late still goes out once (the key stops it going twice) without rescanning all history.
-- Lines ending in "-- PSA" are dropped when the advertiser has no PSA arm (INCLUDE_PSA=0).
select
	t1.advertiser,
	t1.conversion_id,
	t1.conversion_time_utc,
	t1.order_id
	, case when t1.first_event_psa = 'false' or t1.last_event_psa = 'false' then 'treatment' else 'control' end as psa_sample_assignment  -- PSA
from `wired-method-217616.bi_prod.conversion_details` t1
where t1.advertiser_id in ({{ADVERTISER_IDS}})
	and t1.tracking_tag_type = '{{TAG_TYPE}}'
	and ifnull(t1.dedup_flag, 1) = 1
	and t1.conversion_time_utc >= timestamp(from_date)
	and date(t1.conversion_time_utc) <= to_date
