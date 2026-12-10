#!/usr/bin/env bash
# Clear one outbound feed so it can be rebuilt from scratch after a change to its columns or filters.
# Deletes everything under gs://<bucket>/agility/<feed>/ and drops <project>.agility.<feed> (the record of
# what was sent). The next run then re-sends all history from START_DATE.
# Usage:  reset_feed.sh share.env <feed>            # dry run
#         APPLY=1 reset_feed.sh share.env <feed>
# Then:   build_feeds.py ... --only <feed>, then create_feeds.py ... --only <feed> --update --run-now --apply
# Once the client is reading the feed, tell them first: their copy of past files disappears.
set -euo pipefail

[[ $# -eq 2 && -f "$1" ]] || { echo "usage: $0 share.env <feed>" >&2; exit 2; }
# shellcheck disable=SC1090
source "$1"
FEED="$2"
APPLY="${APPLY:-0}"
[[ "${FEED}" =~ ^[a-z0-9_]+$ ]] || { echo "bad feed name: ${FEED}" >&2; exit 2; }

PREFIX="gs://${BUCKET}/agility/${FEED}/"
TABLE="${PROJECT_ID}:agility.${FEED}"

echo "Files to delete under ${PREFIX}:"
gcloud storage ls -r "${PREFIX}**" 2>/dev/null | grep -c . || echo 0
echo "Table to drop: ${TABLE}"
bq show --format=prettyjson "${TABLE}" 2>/dev/null | python3 -c 'import json,sys; print("  rows:", json.load(sys.stdin).get("numRows"))' || echo "  (doesn't exist)"

if [[ "${APPLY}" != "1" ]]; then
	echo; echo "DRY RUN: APPLY=1 to delete"
	exit 0
fi
gcloud storage rm -r "${PREFIX}**" 2>/dev/null || echo "no files"
bq rm -f -t "${TABLE}" || true
echo "Reset ${FEED}. Now update and run its scheduled query."
