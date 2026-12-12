# Central backup diagnostic deployment (isolated)

This diagnostic bridge is intentionally separate from the production Apps Script deployment.

## Safety boundary

- Do **not** edit or redeploy the existing production Apps Script project.
- Create a **new** Apps Script project and paste the contents of `Code.gs` from this folder.
- Create a new, empty Google Drive folder used only for diagnostics.
- In the new Apps Script project's **Project Settings → Script Properties**, add:
  - `CENTRAL_DIAGNOSTIC_ROOT_FOLDER_ID` = ID of that new empty diagnostic folder.
- Do not set `CENTRAL_ROOT_FOLDER_ID` here and do not use the production backup root.
- Deploy this new project as a Web App (execute as the owner; access setting should match the intended test client).
- The production app has a fixed production URL and will continue using it. This diagnostic URL is **not** wired into any customer app.

## What it does

It accepts the same JSON upload contract as the central bridge, performs the same Base64, size, SHA-256 and Drive create/read-back checks, and writes only under the dedicated diagnostic root. Failure responses include a request ID and processing stage; the raw exception and stack remain in the diagnostic Apps Script execution log.

## Safe test procedure

1. Use one test account and a copy of the failing `.saqia` backup, not the live database file.
2. Send the exact upload JSON payload to the diagnostic Web App URL (the fields are `action`, `uid`, `systemType`, `fileName`, `fileBase64`, and `sha256`).
3. If it fails, record the returned `stage` and `requestId`, then find the matching `central_backup_failure` entry in the diagnostic project's Executions log.
4. If it succeeds, the diagnostic folder contains only the test copy. The production backups remain untouched.

## Important limitation

The diagnostic endpoint is deliberately not connected to the installed application. Do not change the production endpoint in the app merely to run this test. To diagnose the failing file itself, the alternative is to attach a copy of that `.saqia` file here so its exact byte size, SHA-256, SQLite integrity and file header can be checked without touching Drive.


## Automated test client

A separate Apps Script client is available in [client/](./client/). It reads a selected backup copy from Google Drive, computes SHA-256, and sends the exact `upload` JSON contract to the diagnostic URL. Follow [client setup instructions](./client/README.md). The client must be deployed as a separate Apps Script project and must never be configured with the production endpoint.

## Reading server-side failures without opening Web App execution details

The diagnostic bridge is isolated from production. Its error response includes a
sanitized `diagnosticDetails` object (error name, message, and a shortened stack)
so the separate diagnostic client can print the server exception in its own
`testCentralBackupUpload` execution log. UID values, common API-key patterns,
long opaque IDs, and URLs are redacted.

After updating from GitHub:

1. Replace the entire contents of `Code.gs` in the separate diagnostic bridge
   Apps Script project with `apps_script/diagnostic/Code.gs`.
2. Save, then open **Deploy → Manage deployments**, edit the existing diagnostic
   Web App deployment, select **New version**, and deploy. Keep the same /exec URL.
3. Replace the entire contents of `Code.gs` in the separate diagnostic client
   project with `apps_script/diagnostic/client/Code.gs`, then save. The client
   project does not need a Web App deployment.
4. Run `testCentralBackupUpload` once. Read the `diagnostic_upload_result`
   console entry in the client execution log; inspect `diagnosticMessage` and
   `diagnosticStack`.

This diagnostic response detail must never be copied into or enabled on the
production backup bridge.
