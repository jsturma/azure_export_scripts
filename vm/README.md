# Azure VM Snapshot Export + Cleanup

This repo contains a single script that will:

- Create snapshot(s) of an Azure VM managed disk (OS disk by default)
- Export/download the snapshot(s) to an on‑prem/local destination path (mounted share is fine)
- Revoke snapshot SAS access and delete the snapshot(s) **only after the download(s) succeed**

## Requirements

- **Azure CLI**: `az` (logged in via `az login`)
- **AzCopy v10+**: `azcopy` (in `PATH`)
- **jq**: `jq` (in `PATH`)

The Azure identity you use must have permission to:

- Read the VM and its disks
- Create/delete snapshots in the target resource group
- Grant/revoke snapshot access (SAS)

## Script

- `azure_vm_snapshot_export_cleanup.sh`

Related:

- If you want to export a **managed disk directly** (not via VM lookup), see `disk/azure_disk_snapshot_export_cleanup.sh`.
- If you want to export an **Azure Blob container/prefix** to on‑prem, see `blob/azure_blob_export.sh`.

Make executable (already done in this workspace, but included here for completeness):

```bash
chmod +x ./azure_vm_snapshot_export_cleanup.sh
```

## Usage

Minimum (OS disk only):

```bash
./azure_vm_snapshot_export_cleanup.sh \
  --subscription "MySubOrSubId" \
  --resource-group "my-rg" \
  --vm-name "my-vm" \
  --dest-dir "/mnt/onprem/azure-exports"
```

Include data disks:

```bash
./azure_vm_snapshot_export_cleanup.sh \
  --subscription "MySubOrSubId" \
  --resource-group "my-rg" \
  --vm-name "my-vm" \
  --dest-dir "/mnt/onprem/azure-exports" \
  --include-data-disks
```

## Options

- `--snapshot-prefix <prefix>`: Snapshot name prefix. Default: `<vm-name>-snap`
- `--sas-seconds <seconds>`: SAS lifetime in seconds. Default: `3600` (min: 300)
- `--concurrency <int>`: AzCopy parallelism tuning (maps to AzCopy `--concurrency-value`). Default: AzCopy default.
- `--include-data-disks`: Also snapshot + export all VM data disks
- `--keep-snapshots-on-failure`: If the script fails, keep snapshots (otherwise it will try to delete them on exit)

## Output

Downloaded files are written into `--dest-dir` as:

- `<snapshotName>.vhd`

Example:

- `myvm-snap-os-20260115T120102Z.vhd`
- `myvm-snap-data1-20260115T120102Z.vhd`

## Safety / Cleanup Behavior

- The script uses a **time-limited SAS URL** (read-only) to download snapshots.
- It will **only delete** the snapshot(s) after **all downloads complete successfully**.
- It will always attempt to **revoke SAS access** on exit (best-effort).
- If you pass `--keep-snapshots-on-failure`, snapshots will be kept when an error occurs (useful for debugging).

## Troubleshooting

- **`ERROR: Missing required command: azcopy`**: Install AzCopy v10+ and ensure it’s in `PATH`.
- **Auth / permissions errors**: Confirm `az login` and that the account has snapshot create/grant/revoke/delete permissions.
- **SAS expired mid-download**: Increase `--sas-seconds` for large disks / slow links.
- **Destination file exists**: The script fails fast to avoid overwriting; remove/rename the existing file or choose a new `--dest-dir`.

