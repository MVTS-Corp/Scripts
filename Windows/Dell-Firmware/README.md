# Dell-Firmware

`Sync-DellFirmwareRepo.ps1` builds local, Lifecycle Controller compatible firmware repositories for selected Dell PowerEdge models, straight from Dell's catalog on downloads.dell.com.

## What It Does

- Downloads Dell's Lifecycle Controller catalog (`Catalog.xml.gz`, BIOS and firmware only).
- Selects packages whose supported systems include the models listed per group in the config.
- Downloads each package to `<Destination>\<group>\<catalog path>`, verifying SHA256 (or MD5 when that is all the catalog gives). Files that fail verification are deleted and retried, never kept.
- Skips files that already exist and verify, so re-runs only fetch new or changed packages.
- Writes a filtered `Catalog.xml` at each group root with `baseLocation` cleared, so the folder can be served to iDRAC or Lifecycle Controller over HTTP, HTTPS, FTP, CIFS, or NFS.
- Logs to `<Destination>\_logs\sync-YYYY-MM-DD_HHmmss.log` (24-hour time).

## Usage

1. Copy `dell-firmware.example.json` to `dell-firmware.json` (gitignored) and set `Destination` and the model groups.
2. Run `runme-listonly.cmd` first. It shows package counts and total size per group and model, and downloads nothing but the catalog.
3. Run `runme.cmd` to download. Safe to stop and re-run at any time.

## Exit Codes

| Code | Meaning |
|------|---------|
| 0 | Success, everything verified |
| 1 | Config, pre-flight, catalog, or disk space error |
| 2 | One or more packages failed after retries |
| 3 | A model matched nothing (only when `FailOnUnmatchedModel` is true) |

If `HeartbeatUrl` (Uptime Kuma push URL) is set, failures push `status=down` and a clean run pushes `status=up`.

## Known Limits

- **13G and older are not in Dell's current catalogs** (end of support life). Those models match nothing and are reported as unmatched. Use an archived repo for 13G.
- **Catalog signature is not verified.** Dell publishes a `.sha512.sign` file for each catalog, but checking it needs GPG and Dell's public key. Per-package integrity relies on the catalog hash (fetched over HTTPS) plus the Dell signature inside each DUP, which Lifecycle Controller checks before applying.
- Model names are matched on the name Dell displays (`R740`, `T640`). Variants such as `R740XD` are separate models and must be listed explicitly.

## Status

| Item | State |
|------|-------|
| PowerShell parse check | Tested (pwsh 7.4) |
| Model filter and SHA256/MD5 hash selection logic | Tested against a sample catalog |
| `-ListOnly` against the live Dell catalog (26.10.15) | Tested 2026-10-18: g14 391 packages / 8.51 GB, g15 313 packages / 6.92 GB |
| Full download and hash verification | Tested 2026-10-18 (14 models): g14 391 / g15 313 packages, 15.43 GB, 0 failures, exit 0 |
| Re-run with 29 models, skip-if-verified | Tested 2026-10-19: g15 73 downloaded / 313 already current, 17.65 GB total selection, 0 failures, exit 0. g14 split not captured. |
| Windows PowerShell 5.1 (via runme.cmd) | Tested 2026-10-18 and 2026-10-19 |
| Unmatched-model suggestions (1.0.1) | Tested 2026-10-18 against the live catalog (T540 and T650 correctly reported as unmatched) |

Version 1.0.1, 2026-10-18.
