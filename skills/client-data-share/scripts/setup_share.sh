#!/usr/bin/env bash
# Build the GCP side of a client data share.
# Usage:  setup_share.sh share.env            # dry run: prints every command
#         APPLY=1 setup_share.sh share.env    # does it
# Every step checks whether its resource exists first, so re-running is safe.
# Scheduled queries are separate: scripts/create_scheduled_query.py.
set -euo pipefail

[[ $# -eq 1 && -f "$1" ]] || { echo "usage: $0 share.env" >&2; exit 2; }
# shellcheck disable=SC1090
source "$1"
APPLY="${APPLY:-0}"

# Project IDs are 6-30 chars: "agility-" + slug + "-data-share" leaves 11 for the slug
[[ "${CLIENT}" =~ ^[a-z][a-z0-9-]*[a-z0-9]$ ]] || { echo "CLIENT must be lowercase letters, digits and hyphens: ${CLIENT}" >&2; exit 2; }
(( ${#PROJECT_ID} <= 30 )) || { echo "${PROJECT_ID} is ${#PROJECT_ID} chars; GCP allows 30, so CLIENT must be 11 chars or fewer" >&2; exit 2; }
(( ${#PROJECT_NAME} <= 30 )) || { echo "\"${PROJECT_NAME}\" is ${#PROJECT_NAME} chars; GCP allows 30 for a display name, so shorten CLIENT_NAME" >&2; exit 2; }

ROLE_ID="$(echo "${CLIENT}" | tr -cd 'a-z0-9')IngestRole"
ROLE="projects/${PROJECT_ID}/roles/${ROLE_ID}"
INGEST_SA="${CLIENT}-ingest@${PROJECT_ID}.iam.gserviceaccount.com"
BI_SA="${CLIENT}-${BI_TOOL}@${PROJECT_ID}.iam.gserviceaccount.com"

run() {
	echo "+ $*" >&2
	if [[ "${APPLY}" == "1" ]]; then "$@"; fi
}
exists() { "$@" >/dev/null 2>&1; }
step() { echo; echo "== $*"; }

[[ "${APPLY}" == "1" ]] && echo "APPLY mode: changes will be made" || echo "DRY RUN: nothing will change (APPLY=1 to apply)"

step "1. Project ${PROJECT_ID}"
if exists gcloud projects describe "${PROJECT_ID}"; then
	echo "exists"
else
	run gcloud projects create "${PROJECT_ID}" --name="${PROJECT_NAME}" --organization="${ORG_ID}"
fi
run gcloud billing projects link "${PROJECT_ID}" --billing-account="${BILLING_ACCOUNT}"

step "2. APIs"
run gcloud services enable --project "${PROJECT_ID}" \
	bigquery.googleapis.com bigquerystorage.googleapis.com bigquerydatatransfer.googleapis.com \
	storage.googleapis.com iam.googleapis.com

step "3. Bucket gs://${BUCKET}"
if exists gcloud storage buckets describe "gs://${BUCKET}"; then
	echo "exists"
else
	run gcloud storage buckets create "gs://${BUCKET}" --project "${PROJECT_ID}" \
		--location="${LOCATION}" --default-storage-class=STANDARD \
		--uniform-bucket-level-access --public-access-prevention
fi

step "4. Custom role ${ROLE_ID}"
if exists gcloud iam roles describe "${ROLE_ID}" --project "${PROJECT_ID}"; then
	echo "exists"
else
	run gcloud iam roles create "${ROLE_ID}" --project "${PROJECT_ID}" \
		--title="${CLIENT_NAME} Ingest Role" \
		--description="Load/unload access to ${BUCKET} bucket" \
		--permissions=storage.buckets.get,storage.objects.create,storage.objects.delete,storage.objects.get,storage.objects.list \
		--stage=GA
fi

step "5. Service accounts"
if [[ "${CREATE_INGEST_SA}" == "1" ]]; then
	if exists gcloud iam service-accounts describe "${INGEST_SA}" --project "${PROJECT_ID}"; then
		echo "${INGEST_SA} exists"
	else
		run gcloud iam service-accounts create "${CLIENT}-ingest" --project "${PROJECT_ID}" --display-name="Bucket-scoped SA"
	fi
fi
if [[ -n "${BI_TOOL}" ]]; then
	if exists gcloud iam service-accounts describe "${BI_SA}" --project "${PROJECT_ID}"; then
		echo "${BI_SA} exists"
	else
		run gcloud iam service-accounts create "${CLIENT}-${BI_TOOL}" --project "${PROJECT_ID}" --display-name="${CLIENT}-${BI_TOOL}"
	fi
fi

step "6. Project IAM"
bind() {
	run gcloud projects add-iam-policy-binding "${PROJECT_ID}" --member="$1" --role="$2" --condition=None --quiet >/dev/null
}
for o in ${OWNERS}; do bind "${o}" roles/owner; done
for m in "${DATA_ENG}" "serviceAccount:${AGILITY_SA}"; do
	for r in roles/bigquery.admin roles/bigquery.jobUser roles/storage.admin "${ROLE}"; do bind "${m}" "${r}"; done
done
if [[ -n "${BI_TOOL}" ]]; then
	bind "serviceAccount:${BI_SA}" roles/bigquery.jobUser
	bind "serviceAccount:${BI_SA}" roles/bigquery.readSessionUser
fi

step "7. Bucket IAM (custom role)"
bucket_members=""
[[ "${CREATE_INGEST_SA}" == "1" ]] && bucket_members="serviceAccount:${INGEST_SA}"
for p in ${CLIENT_BUCKET_PRINCIPALS}; do bucket_members="${bucket_members} ${p}"; done
for m in ${bucket_members}; do
	run gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" --member="${m}" --role="${ROLE}" >/dev/null
done
[[ -z "${CLIENT_BUCKET_PRINCIPALS}" ]] && echo "NOTE: no client principals yet; re-run once you have them"

step "8. Datasets"
for ds in agility "${CLIENT_DS}" "${CLIENT_DS}_source"; do
	if exists bq show --dataset "${PROJECT_ID}:${ds}"; then
		echo "${ds} exists"
	else
		run bq --location="${LOCATION}" mk --dataset "${PROJECT_ID}:${ds}"
	fi
done

step "9. BI tool dataset access (read-only, client-facing datasets)"
if [[ -n "${BI_TOOL}" ]]; then
	for ds in agility "${CLIENT_DS}"; do
		run bq query --project_id="${PROJECT_ID}" --location="${LOCATION}" --use_legacy_sql=false \
			"GRANT \`roles/bigquery.dataViewer\` ON SCHEMA \`${PROJECT_ID}.${ds}\` TO \"serviceAccount:${BI_SA}\""
	done
	echo "NOTE: no key created. If the tool needs one: gcloud iam service-accounts keys create <file> --iam-account ${BI_SA}"
else
	echo "skipped (BI_TOOL empty)"
fi

echo
echo "Done. Next: templates/inbound_external_tables.sql per feed, then scheduled queries."
