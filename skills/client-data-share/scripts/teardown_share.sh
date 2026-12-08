#!/usr/bin/env bash
# Remove a client data share: its scheduled queries in wired-method-217616, then its GCP project
# (which takes the bucket, datasets and service accounts with it).
# Usage:  teardown_share.sh share.env            # dry run: lists what would go
#         APPLY=1 CONFIRM=<PROJECT_ID> teardown_share.sh share.env    # does it
# Scheduled queries go first, otherwise they keep running daily and fail.
# A deleted project can be restored for 30 days (gcloud projects undelete); its ID can never be reused.
set -euo pipefail

[[ $# -eq 1 && -f "$1" ]] || { echo "usage: $0 share.env" >&2; exit 2; }
# shellcheck disable=SC1090
source "$1"
APPLY="${APPLY:-0}"
QUERY_PROJECT="wired-method-217616"

[[ "${PROJECT_ID}" == agility-*-data-share ]] || { echo "refusing: ${PROJECT_ID} isn't an agility-<client>-data-share project" >&2; exit 2; }
if [[ "${APPLY}" == "1" && "${CONFIRM:-}" != "${PROJECT_ID}" ]]; then
	echo "refusing: to delete, also set CONFIRM=${PROJECT_ID}" >&2
	exit 2
fi
[[ "${APPLY}" == "1" ]] && echo "APPLY mode: things will be deleted" || echo "DRY RUN: nothing will change (APPLY=1 CONFIRM=${PROJECT_ID} to apply)"

echo; echo "== Scheduled queries named ${PROJECT_ID}__* in ${QUERY_PROJECT}"
configs="$(bq ls --transfer_config --transfer_location=US --project_id="${QUERY_PROJECT}" --format=json -n 1000 \
	| python3 -c '
import json, sys
prefix = sys.argv[1] + "__"
for c in json.load(sys.stdin):
	if c["displayName"].startswith(prefix):
		print(c["name"] + "\t" + c["displayName"])
' "${PROJECT_ID}")"
if [[ -z "${configs}" ]]; then
	echo "none"
else
	while IFS=$'\t' read -r name display; do
		echo "+ delete ${display} (${name})"
		if [[ "${APPLY}" == "1" ]]; then bq rm -f --transfer_config "${name}"; fi
	done <<< "${configs}"
fi

echo; echo "== Project ${PROJECT_ID}"
if gcloud projects describe "${PROJECT_ID}" >/dev/null 2>&1; then
	gcloud storage ls -r "gs://${BUCKET}/**" 2>/dev/null | grep -c . | xargs echo "files in gs://${BUCKET}:" || true
	echo "+ gcloud projects delete ${PROJECT_ID}"
	if [[ "${APPLY}" == "1" ]]; then gcloud projects delete "${PROJECT_ID}" --quiet; fi
else
	echo "doesn't exist (or already deleted)"
fi

echo; echo "Done."
