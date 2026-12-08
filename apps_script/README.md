# Central Backup Apps Script

## Source files

- `Code.gs` is the canonical Google Apps Script source.
- `apps_script/Code.gs` is a byte-for-byte mirror for the Apps Script project folder.
- Keep both files synchronized. The dedicated Apps Script Validation workflow checks syntax and mirror equality.

## Script Properties

Configure these in **Apps Script → Project Settings → Script Properties**:

| Property | Purpose |
| --- | --- |
| `FIREBASE_WEB_API_KEY` | Firebase Web API key used to verify Firebase ID tokens. |
| `CENTRAL_ROOT_FOLDER_ID` | Google Drive folder ID that contains central backups. |
| `CENTRAL_BINDINGS_SPREADSHEET_ID` | Spreadsheet ID containing the `StationBindings` sheet. |
| `ALLOWED_UIDS` | Required only for first-time station claims; comma, space, or newline separated Firebase UIDs. |

`ALLOWED_UIDS` is checked only when a Firebase UID has no existing station binding. Existing bindings continue to work when the property is absent or later changed. Add the Firebase Auth UID (not the email address) of every purchaser who may perform a first-time claim.

The station registry sheet must use these headers in columns A-C:

`stationUuid`, `uid`, `systemType`

## Upload and restore integrity

- Every upload must include a 64-character hexadecimal `sha256`.
- The bridge verifies the digest before creating Drive folders or files and returns `verified: true`.
- Base64 input is size-checked before decoding and must use canonical RFC 4648 encoding.
- Downloads include a computed SHA-256. Files with a stored digest are verified against it; legacy files without a stored digest remain downloadable with `verified: false`.
- If the base snapshot is corrupt, the Flutter client attempts the latest archive.

## Deployment

GitHub commits do not publish a new Apps Script deployment automatically. After reviewing the validated source, copy the canonical root `Code.gs` into the bound Apps Script project and deploy a new version of the web app. Keep the Script Properties above configured; do not commit secret values.
