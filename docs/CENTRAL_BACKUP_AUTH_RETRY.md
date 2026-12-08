# Central backup authentication and retry behavior

Branch: `feature/ai-development`

## Authentication

- The app requests the normal Firebase ID token with `getIdToken()`. Firebase reuses a still-valid cached token and refreshes it when required.
- The central Apps Script bridge returns the machine-readable code `FIREBASE_TOKEN_REJECTED` when it rejects the supplied ID token.
- Only for that explicit response, the API forces one token refresh with `getIdToken(true)` and retries the same request once.
- A network/transport failure does not trigger a forced token refresh and is not treated as a signed-out session.
- A refreshed token is reused by subsequent requests made through the same central API instance.

## Offline queue and retry

- `central_backup_dirty_since_utc` remains the durable pending marker until the server confirms the upload and the database clears the unchanged marker.
- When Firebase cannot provide a token, the worker returns `false` if no other destination can run. WorkManager therefore retries with the configured exponential backoff.
- The worker does not clear the central pending marker on token or network failure.
- If personal Drive can still run, it may finish independently; a pending central upload still causes the worker to request another attempt.

## Verification notes

- Source-level review confirms the Apps Script bridge emits `FIREBASE_TOKEN_REJECTED` as a distinct code.
- The central API and worker changes were committed to `feature/ai-development`.
- Flutter analyze/tests and Android release build must be taken from the matching GitHub Actions run; do not infer a pass from a successful source edit.
