# Central backup account UID protocol

Branch: `feature/ai-development`

This document supersedes the previous Firebase ID Token verification/retry design.

## Current behavior

- Flutter reads the UID of the Firebase account currently signed in: `FirebaseAuth.instance.currentUser?.uid`.
- Flutter sends that value as `uid` in central upload/download/archive requests.
- Apps Script uses `uid` to select `App_Central_Backups/uid_<UID>/<systemType>`.
- Apps Script does not request or validate Firebase ID Tokens.
- Apps Script does not call Identity Toolkit and does not require `FIREBASE_WEB_API_KEY`.
- The bridge does not use `StationBindings` or `CENTRAL_BINDINGS_SPREADSHEET_ID`.
- The same account UID addresses the same folder from any device.
- Station UUID is not used for central folder selection or restore authorization.
- Local SQLite and Portable JSON restore do not compare station UUID with the current device.

## Durable retry behavior

- `central_backup_dirty_since_utc` remains the durable pending marker until the bridge confirms upload and the database clears the unchanged marker.
- If Firebase has no current signed-in account and therefore no UID is available, the central upload remains queued for a later retry.
- Network/transport failures do not clear the pending marker.
- Personal Drive can still finish independently when its Google authorization is available.

## File integrity checks retained

- SHA-256 is checked before upload and after download.
- Stored size is compared with the received bytes.
- SQLite header, required tables, integrity_check, foreign_key_check, and supported system type remain validated before a local database replacement.
- These checks validate backup contents; they do not compare or authenticate station identity.

## Required deployment update

Publish the current `apps_script/Code.gs` as a new Apps Script deployment version, then build Flutter from the same branch. The previous ID-token diagnostic patch is obsolete for this UID-only bridge.
