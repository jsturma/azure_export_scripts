#!/usr/bin/env bash
set -euo pipefail

#
# azure_disk_snapshot_export_cleanup.sh
#
# Snapshots an Azure managed disk, downloads the snapshot to a local/on-prem path,
# then revokes access and deletes the snapshot ONLY after a successful download.
#
# Requirements:
#   - Azure CLI (`az`) authenticated (`az login`) and with access to the target subscription.
#   - AzCopy v10+ (`azcopy`) installed and in PATH.
#   - jq (`jq`) installed and in PATH.
#

print_usage() {
  cat <<'USAGE'
Usage:
  azure_disk_snapshot_export_cleanup.sh \
    --subscription <subIdOrName> \
    --resource-group <rg> \
    (--disk-name <diskName> | --disk-id <diskResourceId>) \
    --dest-dir <local_or_mounted_onprem_path> \
    [--snapshot-prefix <prefix>] \
    [--sas-seconds <seconds>] \
    [--concurrency <int>] \
    [--keep-snapshot-on-failure]

Examples:
  ./azure_disk_snapshot_export_cleanup.sh \
    --subscription "MySub" \
    --resource-group "rg-prod" \
    --disk-name "vm01_OsDisk_1_0123456789abcdef" \
    --dest-dir "/mnt/onprem/azure-exports"

  ./azure_disk_snapshot_export_cleanup.sh \
    --subscription "00000000-0000-0000-0000-000000000000" \
    --resource-group "rg-prod" \
    --disk-id "/subscriptions/.../resourceGroups/rg-prod/providers/Microsoft.Compute/disks/myDisk" \
    --dest-dir "/Volumes/backup/azure" \
    --sas-seconds 7200

Output:
  Files will be written to --dest-dir as:
    <snapshotName>.vhd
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

SUBSCRIPTION=""
RESOURCE_GROUP=""
DISK_NAME=""
DISK_ID=""
DEST_DIR=""
SNAPSHOT_PREFIX=""
SAS_SECONDS="3600"
CONCURRENCY=""
KEEP_ON_FAILURE="0"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --subscription) SUBSCRIPTION="${2:-}"; shift 2 ;;
    --resource-group) RESOURCE_GROUP="${2:-}"; shift 2 ;;
    --disk-name) DISK_NAME="${2:-}"; shift 2 ;;
    --disk-id) DISK_ID="${2:-}"; shift 2 ;;
    --dest-dir) DEST_DIR="${2:-}"; shift 2 ;;
    --snapshot-prefix) SNAPSHOT_PREFIX="${2:-}"; shift 2 ;;
    --sas-seconds) SAS_SECONDS="${2:-}"; shift 2 ;;
    --concurrency) CONCURRENCY="${2:-}"; shift 2 ;;
    --keep-snapshot-on-failure) KEEP_ON_FAILURE="1"; shift 1 ;;
    -h|--help) print_usage; exit 0 ;;
    *) die "Unknown argument: $1 (use --help)" ;;
  esac
done

[[ -n "$SUBSCRIPTION" ]] || die "--subscription is required"
[[ -n "$RESOURCE_GROUP" ]] || die "--resource-group is required"
[[ -n "$DEST_DIR" ]] || die "--dest-dir is required"

if [[ -n "$DISK_NAME" && -n "$DISK_ID" ]]; then
  die "Provide only one of --disk-name or --disk-id"
fi
if [[ -z "$DISK_NAME" && -z "$DISK_ID" ]]; then
  die "One of --disk-name or --disk-id is required"
fi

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

if [[ -z "$DISK_ID" ]]; then
  DISK_ID="$(az disk show --resource-group "$RESOURCE_GROUP" --name "$DISK_NAME" --query id -o tsv)"
fi
[[ -n "$DISK_ID" ]] || die "Could not resolve disk id (check --disk-name/--disk-id and permissions)"

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
if [[ -z "$SNAPSHOT_PREFIX" ]]; then
  if [[ -n "$DISK_NAME" ]]; then
    SNAPSHOT_PREFIX="${DISK_NAME}-snap"
  else
    SNAPSHOT_PREFIX="disk-snap"
  fi
fi

SNAPSHOT_NAME="${SNAPSHOT_PREFIX}-${STAMP}"
SAS_URL=""
OUT_PATH=""

cleanup_revoke_access() {
  if [[ -n "$SNAPSHOT_NAME" ]]; then
    az snapshot revoke-access --resource-group "$RESOURCE_GROUP" --name "$SNAPSHOT_NAME" >/dev/null 2>&1 || true
  fi
}

cleanup_delete_snapshot() {
  if [[ -n "$SNAPSHOT_NAME" ]]; then
    az snapshot delete --resource-group "$RESOURCE_GROUP" --name "$SNAPSHOT_NAME" >/dev/null 2>&1 || true
  fi
}

on_exit() {
  local exit_code="$?"
  cleanup_revoke_access
  if [[ "$exit_code" -ne 0 && "$KEEP_ON_FAILURE" == "1" ]]; then
    echo "Non-zero exit ($exit_code). Keeping snapshot due to --keep-snapshot-on-failure." >&2
    return "$exit_code"
  fi
  return "$exit_code"
}
trap on_exit EXIT

echo "Disk id:        $DISK_ID"
echo "Resource group: $RESOURCE_GROUP"
echo "Subscription:   $SUBSCRIPTION"
echo "Dest dir:       $DEST_DIR"
echo "Concurrency:    ${CONCURRENCY:-<azcopy default>}"
echo "Snapshot name:  $SNAPSHOT_NAME"

echo ""
echo "Step 1/3: Create snapshot"
az snapshot create \
  --resource-group "$RESOURCE_GROUP" \
  --name "$SNAPSHOT_NAME" \
  --source "$DISK_ID" \
  -o none

echo ""
echo "Step 2/3: Grant SAS + download"
SAS_URL="$(az snapshot grant-access \
  --resource-group "$RESOURCE_GROUP" \
  --name "$SNAPSHOT_NAME" \
  --duration-in-seconds "$SAS_SECONDS" \
  --access-level Read \
  --query accessSas -o tsv)"
[[ -n "$SAS_URL" ]] || die "Failed to obtain SAS URL for snapshot '$SNAPSHOT_NAME'"

OUT_PATH="${DEST_DIR%/}/${SNAPSHOT_NAME}.vhd"
if [[ -e "$OUT_PATH" ]]; then
  die "Destination file already exists: $OUT_PATH"
fi

AZCOPY_ARGS=()
if [[ -n "$CONCURRENCY" ]]; then
  AZCOPY_ARGS+=(--concurrency-value="$CONCURRENCY")
fi

azcopy copy "$SAS_URL" "$OUT_PATH" --from-to=BlobLocal --check-length=true "${AZCOPY_ARGS[@]}"
[[ -f "$OUT_PATH" ]] || die "Download completed but output file not found: $OUT_PATH"

size="$(stat -f%z "$OUT_PATH" 2>/dev/null || stat -c%s "$OUT_PATH" 2>/dev/null || echo 0)"
if [[ "$size" -le 0 ]]; then
  die "Downloaded file is empty: $OUT_PATH"
fi

echo ""
echo "Step 3/3: Revoke access + delete snapshot (after successful download)"
cleanup_revoke_access
cleanup_delete_snapshot

echo ""
echo "Done. Exported file:"
echo "  - $OUT_PATH"

