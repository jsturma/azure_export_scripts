#!/usr/bin/env bash
set -euo pipefail

#
# azure_blob_export.sh
#
# Exports/downloads Azure Blob Storage content (a container, or a "folder" prefix within a container)
# to a local/on-prem directory using a short-lived SAS URL and AzCopy.
#
# Notes:
#   - This script does NOT delete or modify Azure data.
#   - SAS access is time-limited (expiry); unlike snapshots, there is no revoke step for SAS here.
#
# Requirements:
#   - Azure CLI (`az`) authenticated (`az login`) and with access to the target subscription.
#   - AzCopy v10+ (`azcopy`) installed and in PATH.
#   - jq (`jq`) installed and in PATH.
#

print_usage() {
  cat <<'USAGE'
Usage:
  azure_blob_export.sh \
    --subscription <subIdOrName> \
    --resource-group <rg> \
    --storage-account <accountName> \
    --container <containerName> \
    --dest-dir <local_or_mounted_onprem_path> \
    [--prefix <virtual_folder_prefix>] \
    [--sas-seconds <seconds>] \
    [--concurrency <int>] \
    [--account-key <storageAccountKey>]

Examples:
  # Export entire container:
  ./azure_blob_export.sh \
    --subscription "MySub" \
    --resource-group "rg-prod" \
    --storage-account "mystorageacct" \
    --container "backups" \
    --dest-dir "/mnt/onprem/azure-blob"

  # Export only a folder/prefix inside a container:
  ./azure_blob_export.sh \
    --subscription "MySub" \
    --resource-group "rg-prod" \
    --storage-account "mystorageacct" \
    --container "backups" \
    --prefix "2026/01/" \
    --dest-dir "/mnt/onprem/azure-blob"

Notes:
  - Default auth uses Azure AD (user delegation SAS): requires `az login`.
  - If you pass --account-key, SAS is generated with the account key (avoid putting keys in shell history).
USAGE
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

need_cmd() {
  (("$#" > 0)) || die "need_cmd: at least one command name is required"
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || die "Missing required command: $cmd"
  done
}

iso_expiry_from_now() {
  local seconds="$1"
  local epoch
  epoch="$(date -u +%s)"
  if date -u -d "@0" +%Y-%m-%dT%H:%MZ >/dev/null 2>&1; then
    date -u -d "@$((epoch + seconds))" +%Y-%m-%dT%H:%MZ
  else
    # BSD date (macOS)
    date -u -v+"${seconds}"S +%Y-%m-%dT%H:%MZ
  fi
}

SUBSCRIPTION=""
RESOURCE_GROUP=""
STORAGE_ACCOUNT=""
CONTAINER=""
DEST_DIR=""
PREFIX=""
SAS_SECONDS="3600"
CONCURRENCY=""
ACCOUNT_KEY=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --subscription) SUBSCRIPTION="${2:-}"; shift 2 ;;
    --resource-group) RESOURCE_GROUP="${2:-}"; shift 2 ;;
    --storage-account) STORAGE_ACCOUNT="${2:-}"; shift 2 ;;
    --container) CONTAINER="${2:-}"; shift 2 ;;
    --dest-dir) DEST_DIR="${2:-}"; shift 2 ;;
    --prefix) PREFIX="${2:-}"; shift 2 ;;
    --sas-seconds) SAS_SECONDS="${2:-}"; shift 2 ;;
    --concurrency) CONCURRENCY="${2:-}"; shift 2 ;;
    --account-key) ACCOUNT_KEY="${2:-}"; shift 2 ;;
    -h|--help) print_usage; exit 0 ;;
    *) die "Unknown argument: $1 (use --help)" ;;
  esac
done

[[ -n "$SUBSCRIPTION" ]] || die "--subscription is required"
[[ -n "$RESOURCE_GROUP" ]] || die "--resource-group is required"
[[ -n "$STORAGE_ACCOUNT" ]] || die "--storage-account is required"
[[ -n "$CONTAINER" ]] || die "--container is required"
[[ -n "$DEST_DIR" ]] || die "--dest-dir is required"

need_cmd az azcopy jq

if [[ ! -d "$DEST_DIR" ]]; then
  die "--dest-dir does not exist or is not a directory: $DEST_DIR"
fi

if ! [[ "$SAS_SECONDS" =~ ^[0-9]+$ ]]; then
  die "--sas-seconds must be an integer number of seconds"
fi
if (( SAS_SECONDS < 300 )); then
  die "--sas-seconds must be at least 300 seconds"
fi

if [[ -n "$CONCURRENCY" ]]; then
  if ! [[ "$CONCURRENCY" =~ ^[0-9]+$ ]]; then
    die "--concurrency must be an integer"
  fi
  if (( CONCURRENCY < 1 )); then
    die "--concurrency must be at least 1"
  fi
fi

az account set --subscription "$SUBSCRIPTION" >/dev/null

BLOB_ENDPOINT="$(az storage account show \
  --resource-group "$RESOURCE_GROUP" \
  --name "$STORAGE_ACCOUNT" \
  --query primaryEndpoints.blob -o tsv)"
[[ -n "$BLOB_ENDPOINT" ]] || die "Could not resolve blob endpoint for storage account '$STORAGE_ACCOUNT' (check rg/name/permissions)"
BLOB_ENDPOINT="${BLOB_ENDPOINT%/}/"

EXPIRY="$(iso_expiry_from_now "$SAS_SECONDS")"

echo "Subscription:     $SUBSCRIPTION"
echo "Resource group:   $RESOURCE_GROUP"
echo "Storage account:  $STORAGE_ACCOUNT"
echo "Container:        $CONTAINER"
echo "Prefix:           ${PREFIX:-<none>}"
echo "Dest dir:         $DEST_DIR"
echo "Concurrency:      ${CONCURRENCY:-<azcopy default>}"
echo "SAS expires (UTC): $EXPIRY"

echo ""
echo "Step 1/2: Generate SAS"
SAS=""
if [[ -n "$ACCOUNT_KEY" ]]; then
  SAS="$(az storage container generate-sas \
    --account-name "$STORAGE_ACCOUNT" \
    --name "$CONTAINER" \
    --permissions rl \
    --https-only \
    --expiry "$EXPIRY" \
    --account-key "$ACCOUNT_KEY" \
    -o tsv)"
else
  SAS="$(az storage container generate-sas \
    --account-name "$STORAGE_ACCOUNT" \
    --name "$CONTAINER" \
    --permissions rl \
    --https-only \
    --expiry "$EXPIRY" \
    --auth-mode login \
    --as-user \
    -o tsv)"
fi

SAS="${SAS#\?}"
[[ -n "$SAS" ]] || die "Failed to generate SAS (check permissions; for AAD, ensure 'az login' and adequate storage RBAC)"

SRC_URL="${BLOB_ENDPOINT}${CONTAINER}"
if [[ -n "$PREFIX" ]]; then
  CLEAN_PREFIX="${PREFIX#/}"
  SRC_URL="${SRC_URL}/${CLEAN_PREFIX}"
fi
SRC_URL="${SRC_URL}?${SAS}"

echo ""
echo "Step 2/2: Download with AzCopy"
AZCOPY_ARGS=()
if [[ -n "$CONCURRENCY" ]]; then
  AZCOPY_ARGS+=(--concurrency-value="$CONCURRENCY")
fi

azcopy copy "$SRC_URL" "$DEST_DIR" \
  --from-to=BlobLocal \
  --recursive=true \
  --overwrite=false \
  --check-length=true \
  "${AZCOPY_ARGS[@]}"

echo ""
echo "Done."
echo "Downloaded into: $DEST_DIR"

