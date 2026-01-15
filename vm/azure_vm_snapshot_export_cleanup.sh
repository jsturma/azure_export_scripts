#!/usr/bin/env bash
set -euo pipefail

#
# azure_vm_snapshot_export_cleanup.sh
#
# Snapshots an Azure VM's managed disk(s), downloads the snapshot(s) to a local/on-prem path,
# then revokes access and deletes the snapshot(s) ONLY after a successful download.
#
# Requirements:
#   - Azure CLI (`az`) authenticated (`az login`) and with access to the target subscription.
#   - AzCopy v10+ (`azcopy`) installed and in PATH.
#
# Notes:
#   - This script snapshots the OS disk by default.
#   - Use --include-data-disks to snapshot + export all data disks too.
#   - Snapshot download uses a time-limited SAS URL (default 1 hour).
#

print_usage() {
  cat <<'USAGE'
Usage:
  azure_vm_snapshot_export_cleanup.sh \
    --subscription <subIdOrName> \
    --resource-group <rg> \
    --vm-name <vm> \
    --dest-dir <local_or_mounted_onprem_path> \
    [--snapshot-prefix <prefix>] \
    [--sas-seconds <seconds>] \
    [--concurrency <int>] \
    [--include-data-disks] \
    [--keep-snapshots-on-failure]

Examples:
  ./azure_vm_snapshot_export_cleanup.sh \
    --subscription "MySub" \
    --resource-group "rg-prod" \
    --vm-name "vm01" \
    --dest-dir "/mnt/onprem/azure-exports"

  ./azure_vm_snapshot_export_cleanup.sh \
    --subscription "00000000-0000-0000-0000-000000000000" \
    --resource-group "rg-prod" \
    --vm-name "vm01" \
    --dest-dir "/Volumes/backup/azure" \
    --include-data-disks \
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
VM_NAME=""
DEST_DIR=""
SNAPSHOT_PREFIX=""
SAS_SECONDS="3600"
CONCURRENCY=""
INCLUDE_DATA_DISKS="0"
KEEP_ON_FAILURE="0"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --subscription) SUBSCRIPTION="${2:-}"; shift 2 ;;
    --resource-group) RESOURCE_GROUP="${2:-}"; shift 2 ;;
    --vm-name) VM_NAME="${2:-}"; shift 2 ;;
    --dest-dir) DEST_DIR="${2:-}"; shift 2 ;;
    --snapshot-prefix) SNAPSHOT_PREFIX="${2:-}"; shift 2 ;;
    --sas-seconds) SAS_SECONDS="${2:-}"; shift 2 ;;
    --concurrency) CONCURRENCY="${2:-}"; shift 2 ;;
    --include-data-disks) INCLUDE_DATA_DISKS="1"; shift 1 ;;
    --keep-snapshots-on-failure) KEEP_ON_FAILURE="1"; shift 1 ;;
    -h|--help) print_usage; exit 0 ;;
    *) die "Unknown argument: $1 (use --help)" ;;
  esac
done

[[ -n "$SUBSCRIPTION" ]] || die "--subscription is required"
[[ -n "$RESOURCE_GROUP" ]] || die "--resource-group is required"
[[ -n "$VM_NAME" ]] || die "--vm-name is required"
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

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
if [[ -z "$SNAPSHOT_PREFIX" ]]; then
  SNAPSHOT_PREFIX="${VM_NAME}-snap"
fi

az account set --subscription "$SUBSCRIPTION" >/dev/null

VM_JSON="$(az vm show --resource-group "$RESOURCE_GROUP" --name "$VM_NAME" -o json)"

OS_DISK_ID="$(jq -r '.storageProfile.osDisk.managedDisk.id // empty' <<<"$VM_JSON")"
[[ -n "$OS_DISK_ID" ]] || die "Could not determine OS disk managedDisk.id for VM '$VM_NAME' (is it using managed disks?)"

DISK_IDS=("$OS_DISK_ID")

if [[ "$INCLUDE_DATA_DISKS" == "1" ]]; then
  mapfile -t DATA_DISK_IDS < <(jq -r '.storageProfile.dataDisks[]?.managedDisk.id // empty' <<<"$VM_JSON")
  if [[ "${#DATA_DISK_IDS[@]}" -gt 0 ]]; then
    DISK_IDS+=("${DATA_DISK_IDS[@]}")
  fi
fi

echo "VM:            $VM_NAME"
echo "Resource group: $RESOURCE_GROUP"
echo "Subscription:   $SUBSCRIPTION"
echo "Dest dir:       $DEST_DIR"
echo "Concurrency:    ${CONCURRENCY:-<azcopy default>}"
echo "Disks to export: ${#DISK_IDS[@]}"

SNAPSHOT_NAMES=()
SNAPSHOT_SAS_URLS=()
DOWNLOAD_PATHS=()

cleanup_revoke_access() {
  # Best-effort: revoke SAS access if it was granted.
  local i
  for i in "${!SNAPSHOT_NAMES[@]}"; do
    local snap="${SNAPSHOT_NAMES[$i]}"
    if [[ -n "$snap" ]]; then
      az snapshot revoke-access --resource-group "$RESOURCE_GROUP" --name "$snap" >/dev/null 2>&1 || true
    fi
  done
}

cleanup_delete_snapshots() {
  # Best-effort delete of snapshots.
  local i
  for i in "${!SNAPSHOT_NAMES[@]}"; do
    local snap="${SNAPSHOT_NAMES[$i]}"
    if [[ -n "$snap" ]]; then
      az snapshot delete --resource-group "$RESOURCE_GROUP" --name "$snap" >/dev/null 2>&1 || true
    fi
  done
}

on_exit() {
  local exit_code="$?"
  cleanup_revoke_access
  if [[ "$exit_code" -ne 0 && "$KEEP_ON_FAILURE" == "1" ]]; then
    echo "Non-zero exit ($exit_code). Keeping snapshots due to --keep-snapshots-on-failure." >&2
    return "$exit_code"
  fi
  return "$exit_code"
}
trap on_exit EXIT

create_snapshot_and_sas() {
  local disk_id="$1"
  local suffix="$2"
  local snap_name="${SNAPSHOT_PREFIX}-${suffix}-${STAMP}"

  echo ""
  echo "Creating snapshot: $snap_name"
  az snapshot create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$snap_name" \
    --source "$disk_id" \
    -o none

  echo "Granting read access (SAS ${SAS_SECONDS}s): $snap_name"
  local sas_url
  sas_url="$(az snapshot grant-access \
    --resource-group "$RESOURCE_GROUP" \
    --name "$snap_name" \
    --duration-in-seconds "$SAS_SECONDS" \
    --access-level Read \
    --query accessSas -o tsv)"

  [[ -n "$sas_url" ]] || die "Failed to obtain SAS URL for snapshot '$snap_name'"

  SNAPSHOT_NAMES+=("$snap_name")
  SNAPSHOT_SAS_URLS+=("$sas_url")
}

download_snapshot() {
  local sas_url="$1"
  local out_path="$2"

  echo "Downloading to: $out_path"
  # AzCopy requires quoting; use --overwrite=prompt? Make it non-interactive: fail if exists.
  if [[ -e "$out_path" ]]; then
    die "Destination file already exists: $out_path"
  fi

  # On macOS/Linux, azcopy can write to a local path. Use --from-to=BlobLocal to avoid guessing.
  local azcopy_args=()
  if [[ -n "$CONCURRENCY" ]]; then
    azcopy_args+=(--concurrency-value="$CONCURRENCY")
  fi

  azcopy copy "$sas_url" "$out_path" --from-to=BlobLocal --check-length=true "${azcopy_args[@]}"

  if [[ ! -f "$out_path" ]]; then
    die "Download completed but output file not found: $out_path"
  fi

  # Basic sanity: ensure non-empty.
  local size
  size="$(stat -f%z "$out_path" 2>/dev/null || stat -c%s "$out_path" 2>/dev/null || echo 0)"
  if [[ "$size" -le 0 ]]; then
    die "Downloaded file is empty: $out_path"
  fi
}

echo ""
echo "Step 1/3: Create snapshot(s) + SAS URL(s)"
for idx in "${!DISK_IDS[@]}"; do
  disk_id="${DISK_IDS[$idx]}"
  suffix="os"
  if [[ "$idx" -gt 0 ]]; then
    suffix="data${idx}"
  fi
  create_snapshot_and_sas "$disk_id" "$suffix"
done

echo ""
echo "Step 2/3: Download snapshot(s) to on-prem destination"
for i in "${!SNAPSHOT_NAMES[@]}"; do
  snap="${SNAPSHOT_NAMES[$i]}"
  sas="${SNAPSHOT_SAS_URLS[$i]}"
  out="${DEST_DIR%/}/${snap}.vhd"
  DOWNLOAD_PATHS+=("$out")
  download_snapshot "$sas" "$out"
done

echo ""
echo "Step 3/3: Revoke access + delete snapshot(s) (after successful download)"
cleanup_revoke_access
cleanup_delete_snapshots

echo ""
echo "Done. Exported files:"
for p in "${DOWNLOAD_PATHS[@]}"; do
  echo "  - $p"
done

