declare from_date date default '{{PREVIEW_FROM}}';  -- window for manual runs and previews;
declare to_date date default '{{PREVIEW_TO}}';      -- production sets both itself
-- key: spend_date_utc, adgroup_id
-- from: after_last_sent spend_date_utc
-- to: complete_impressions_day
-- schedule: every day 12:00
--
-- Trade Desk spend (USD) per day, campaign and ad group, PSA (control) spend excluded. The first
-- production run sends everything from START_DATE (the seed); after that each run starts the day
-- after the last one sent and stops at the last day whose impressions have fully loaded, so a day
-- goes out once and complete. Named without its grain so the grain can change.
with spend as (
	select
		date(i.log_entry_time) as spend_date_utc,
		i.campaign_id,
		i.ad_group_id as adgroup_id,
		sum(i.advertiser_cost_in_us_dollars) as spend
	from `wired-method-217616.reds_s3.impressions_all` i
	left join `wired-method-217616.marketing_science_utility.audience_info` a
		on i.audience_id = a.audience_id
	where i.advertiser_id in ({{ADVERTISER_IDS}})
		and i.log_entry_time >= timestamp(from_date)
		and date(i.log_entry_time) <= to_date
		and a.psa is not true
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
