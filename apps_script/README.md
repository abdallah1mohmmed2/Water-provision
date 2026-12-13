# Central Backup Apps Script

## Source files

- `Code.gs` is the canonical Google Apps Script source.
- `apps_script/Code.gs` is a byte-for-byte mirror for the Apps Script project folder.
- Keep both files synchronized. The Apps Script Validation workflow checks syntax and mirror equality.

## Script Properties

Configure this property in **Apps Script → Project Settings → Script Properties**:

| Property | Purpose |
| --- | --- |
| `CENTRAL_ROOT_FOLDER_ID` | ID only of the Google Drive folder that contains central backups. Do not paste the full Drive URL. |

The app sends the UID of the Firebase account currently signed in. The bridge uses that UID as a stable account key stored in the account folder description; it does not verify Firebase ID tokens, call Identity Toolkit, or use a station-binding spreadsheet. A device signed in to the same Firebase account addresses the same account folder.

## Drive layout and station filenames

```
App_Central_Backups/
  <station name> — uid_<first 8 UID characters>/
    <system type>/
      base_<station name>.saqia
      archives/
        archive_<station name>_<UTC timestamp>.saqia
```

- The account folder is displayed using the station name plus a short UID suffix; the full UID is retained in the folder description for stable lookup.
- Existing `uid_<UID>` folders are renamed in place on the next successful upload; their contents and file IDs are preserved.
- The base file name includes the station name supplied by the app.
- Each successful base upload also creates a timestamped archive with the same station name.
- The bridge retains the newest 10 archives per UID and system type.
- The old `base_snapshot.saqia` filename remains supported for existing backups.

## Upload and restore integrity

- Every upload must include a 64-character hexadecimal `sha256`.
- The bridge verifies the digest before accepting the file and returns `verified: true`.
- Base64 input is size-checked before decoding and must use canonical RFC 4648 encoding.
- Downloads include a computed SHA-256. Files with a stored digest are verified against it; legacy files without a stored digest remain downloadable with `verified: false`.
- The Flutter client requests the latest base snapshot, regardless of the station-specific filename. If the base snapshot is corrupt, it attempts the newest archive.

## Deployment

GitHub commits do not publish a new Apps Script deployment automatically. After reviewing the validated source, copy the canonical root `Code.gs` into the bound Apps Script project and deploy a new version of the web app. Keep `CENTRAL_ROOT_FOLDER_ID` configured; do not commit secret values.


## Backup retention and safe replacement

Each station/system folder keeps one fixed base file plus at most 10 dated archives.
For every base upload, the bridge writes and verifies the new archive first, then
writes and verifies the replacement base. Only after both files pass size and
SHA-256 checks does it prune the oldest archive. The fixed base is never included
in archive retention and is never deleted by cleanup. If archive creation fails,
the previous base is untouched; if base replacement fails, the previous base and
the newly verified archive remain available.

Personal Google Drive follows the same policy: one stable base file is updated
in place, while each successful backup adds a dated archive; only the oldest
archive is deleted after the new archive and base have both uploaded successfully.
