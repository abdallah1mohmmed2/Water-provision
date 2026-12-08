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

A first-time station claim is authorized by the Firebase Authentication account itself: the bridge verifies the Firebase ID token, confirms the account exists and is not disabled, then creates the binding. Add purchaser accounts manually in Firebase Console → Authentication → Users. No separate UID list or `ALLOWED_UIDS` Script Property is needed. Keep public account creation disabled unless every newly created Firebase account is intended to be eligible for a station claim.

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
