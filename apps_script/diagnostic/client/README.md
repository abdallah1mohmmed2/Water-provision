# Isolated diagnostic upload client

This helper is for testing one backup file against the **separate diagnostic Apps Script deployment**. It is not part of the Android app and does not change the production backup endpoint.

## Safety

- Create a separate Apps Script project for this client.
- Paste `Code.gs` from this folder into that project.
- The client sends the selected Drive file only to `DIAGNOSTIC_WEB_APP_URL`.
- Never set that property to the production URL.
- Do not add UIDs, Drive file IDs, URLs, API keys, or backup files to GitHub.
- The client does not modify, rename, or delete the selected Drive file.
- Use a copy of the failing `.saqia` file, not the live database.

## Configure the client

In the client Apps Script project, open **Project Settings → Script Properties** and add:

| Property | Value |
|---|---|
| `DIAGNOSTIC_WEB_APP_URL` | The separate diagnostic Web App URL ending in `/exec` |
| `DIAGNOSTIC_DRIVE_FILE_ID` | ID of the test backup file in Google Drive |
| `DIAGNOSTIC_UID` | The Firebase UID used by the app for this test |
| `DIAGNOSTIC_SYSTEM_TYPE` | `diesel`, `solar`, or `equivalent_hybrid` |

Optional property:

- `DIAGNOSTIC_FILE_NAME`: set this only if the app sent a different logical filename from the Drive file's current name. It must be an accepted `.saqia` filename.

## Run

1. In the Apps Script editor, select `testCentralBackupUpload`.
2. Click **Run** and approve the requested Google Drive and external-request permissions.
3. Open **Executions** in this client project to see the result.
4. If it fails, copy the returned `stage` and `requestId`, then open **Executions** in the separate diagnostic bridge project and locate the matching `central_backup_failure` log.

A successful result reports `status: success`, `verified: true`, the byte size, and SHA-256. The file itself is not logged.

## File requirements

The diagnostic bridge accepts the same upload contract as the app and enforces a 15 MiB limit. It accepts these filename patterns only:

- `base_snapshot.saqia`
- `base_<station-name>.saqia`
- `archive_<name>.saqia`

A `.db` file is not an equivalent test of the app's `.saqia` upload request and will be rejected by filename validation. Do not merely change its extension; select the original failing `.saqia` backup copy.

## What this does not do

- It does not connect to or change the installed app.
- It does not read or write the production backup folder.
- It does not repair or alter the backup file.
- It does not prove that the Android app's request construction is correct; it isolates the diagnostic bridge's handling of the selected file.
