# Azure Blob Storage Export (Container / Prefix) to On‑Prem

This directory contains a script that will:

- Generate a short‑lived SAS URL for an Azure Blob **container**
- Download the container (or a “folder” **prefix**) to an on‑prem/local destination path (mounted share is fine)

It does **not** delete or modify Azure data.

## Requirements

- **Azure CLI**: `az` (logged in via `az login`)
- **AzCopy v10+**: `azcopy` (in `PATH`)

## Script

- `azure_blob_export.sh`

Make executable:

```bash
chmod +x ./azure_blob_export.sh
```

## Usage

Export an entire container:

```bash
./azure_blob_export.sh \
  --subscription "MySubOrSubId" \
  --resource-group "my-rg" \
  --storage-account "mystorageacct" \
  --container "my-container" \
  --dest-dir "/mnt/onprem/azure-blob"
```

Export only a prefix (virtual folder) inside the container:

```bash
./azure_blob_export.sh \
  --subscription "MySubOrSubId" \
  --resource-group "my-rg" \
  --storage-account "mystorageacct" \
  --container "my-container" \
  --prefix "2026/01/" \
  --dest-dir "/mnt/onprem/azure-blob"
```

## Notes

- The script generates a **time-limited SAS** (default 1 hour). For large exports / slow links, increase `--sas-seconds`.
- By default it generates a **user delegation SAS** using your Azure AD login (`az login`). If needed, you can pass `--account-key` to generate SAS with the storage account key (avoid putting keys directly in shell history).
- AzCopy transfers multiple files **in parallel by default**. If you want to tune parallelism, pass `--concurrency <int>` to the script (it maps to AzCopy `--concurrency-value`).

