# Azure Managed Disk Snapshot Export + Cleanup

This directory contains a script that will:

- Create a snapshot of an Azure managed disk
- Export/download the snapshot to an on‑prem/local destination path (mounted share is fine)
- Revoke snapshot SAS access and delete the snapshot **only after the download succeeds**

## Requirements

- **Azure CLI**: `az` (logged in via `az login`)
- **AzCopy v10+**: `azcopy` (in `PATH`)

The Azure identity you use must have permission to:

- Read the disk
- Create/delete snapshots in the target resource group
- Grant/revoke snapshot access (SAS)

## Script

- `azure_disk_snapshot_export_cleanup.sh`

Related:

- If you want to export an **Azure Blob container/prefix** to on‑prem, see `blob/azure_blob_export.sh`.

Make executable:

```bash
chmod +x ./azure_disk_snapshot_export_cleanup.sh
```

## Usage

By disk name:

```bash
./azure_disk_snapshot_export_cleanup.sh \
  --subscription "MySubOrSubId" \
  --resource-group "my-rg" \
  --disk-name "my-disk" \
  --dest-dir "/mnt/onprem/azure-exports"
```

By disk id:

```bash
./azure_disk_snapshot_export_cleanup.sh \
  --subscription "MySubOrSubId" \
  --resource-group "my-rg" \
  --disk-id "/subscriptions/.../resourceGroups/.../providers/Microsoft.Compute/disks/..." \
  --dest-dir "/mnt/onprem/azure-exports"
```

## Output

Downloaded files are written into `--dest-dir` as:

- `<snapshotName>.vhd`

## Options

- `--snapshot-prefix <prefix>`: Snapshot name prefix (default: `<disk-name>-snap` or `disk-snap`)
- `--sas-seconds <seconds>`: SAS lifetime in seconds. Default: `3600` (min: 300)
- `--concurrency <int>`: AzCopy parallelism tuning (maps to AzCopy `--concurrency-value`). Default: AzCopy default.
- `--keep-snapshot-on-failure`: If the script fails, keep the snapshot (useful for debugging)
