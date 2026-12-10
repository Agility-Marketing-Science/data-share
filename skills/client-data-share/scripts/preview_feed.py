#!/usr/bin/env python3
"""Run a feed definition read-only against real data and show what it would send.

	preview_feed.py <folder>/feeds/<feed>.sql [--from YYYY-MM-DD] [--to YYYY-MM-DD] [--limit 20]
	preview_feed.py <folder>/feeds/<feed>.sql --from <START_DATE> --estimate

Needs no share project: the SELECT reads only the warehouse. The window defaults to the one the
file declares. Prints the row count, whether the key columns are unique and never null (both are
required, or rows get skipped or sent twice), and sample rows. --estimate runs nothing: it reports
how much data the window would scan, e.g. for the seed (START_DATE to yesterday).
"""
import argparse
import datetime
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import feedlib  # noqa: E402


def main():
	ap = argparse.ArgumentParser()
	ap.add_argument("feed")
	ap.add_argument("--from", dest="from_date")
	ap.add_argument("--to", dest="to_date")
	ap.add_argument("--limit", type=int, default=20)
	ap.add_argument("--estimate", action="store_true", help="report the scan size only; runs nothing")
	a = ap.parse_args()

	feed = feedlib.parse_feed(a.feed)
	to_default = a.to_date or ((datetime.datetime.now(datetime.timezone.utc).date() - datetime.timedelta(days=1)).isoformat() if a.estimate else None)
	from_date, to_date = feedlib.default_window(feed, a.from_date, to_default)
	sql = feedlib.with_window(feed["select"], f"DATE '{from_date}'", f"DATE '{to_date}'")
	how = f"from {feed['from']}" + (f" {feed['from_col']}" if feed["from_col"] else "") + (f" {feed['lookback']}" if feed["lookback"] else "")
	print(f"feed {feed['name']}  window {from_date} .. {to_date}  key ({', '.join(feed['keys'])})")
	print(f"production: {how}, to {feed['to']}, {feed['schedule']} UTC\n")

	if a.estimate:
		out = json.loads(feedlib.bq(sql, fmt="json", dry_run=True))
		gb = int(out["statistics"]["totalBytesProcessed"]) / 1e9
		print(f"would scan about {gb:,.1f} GB for this window (an upper bound; no data read)")
		return

	stats = feedlib.key_stats(feed, from_date, to_date)
	print(f"rows {stats['rows_']}   duplicate keys {stats['duplicate_keys']}   null keys {stats['null_keys']}\n")
	print(feedlib.bq(f"select * from (\n{sql}\n) limit {a.limit}", max_rows=a.limit))
	if stats["duplicate_keys"] or stats["null_keys"]:
		print("NOT READY: the key must be unique and never null before this feed can be approved.")


if __name__ == "__main__":
	try:
		main()
	except feedlib.FeedError as e:
		sys.exit(str(e))
