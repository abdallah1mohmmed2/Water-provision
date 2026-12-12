/**
 * منظومة السقيا — isolated diagnostic upload client.
 *
 * Run only from a separate Apps Script project.
 * This client reads one selected Drive file and posts it ONLY to the
 * diagnostic Web App URL configured below. It never calls production.
 *
 * Script Properties required:
 *   DIAGNOSTIC_WEB_APP_URL       = isolated diagnostic /exec URL
 *   DIAGNOSTIC_DRIVE_FILE_ID     = Drive ID of the failing .saqia backup copy
 *   DIAGNOSTIC_UID               = Firebase UID used by the app for this test
 *   DIAGNOSTIC_SYSTEM_TYPE       = diesel | solar | equivalent_hybrid
 *
 * Optional:
 *   DIAGNOSTIC_FILE_NAME         = exact .saqia filename sent by the app.
 *                                  If omitted, the Drive file's name is used.
 */

const DIAGNOSTIC_UPLOAD_MAX_BYTES = 15 * 1024 * 1024;
const DIAGNOSTIC_ALLOWED_SYSTEM_TYPES = [
  'diesel',
  'solar',
  'equivalent_hybrid'
];

function testCentralBackupUpload() {
  const props = PropertiesService.getScriptProperties();
  const url = requiredDiagnosticProperty_(props, 'DIAGNOSTIC_WEB_APP_URL');
  const driveFileId = requiredDiagnosticProperty_(props, 'DIAGNOSTIC_DRIVE_FILE_ID');
  const uid = requiredDiagnosticProperty_(props, 'DIAGNOSTIC_UID');
  const systemType = requiredDiagnosticProperty_(props, 'DIAGNOSTIC_SYSTEM_TYPE');

  if (!/^https:\/\/script\.google\.com\/macros\/s\/[^/]+\/exec(?:\?.*)?$/.test(url)) {
    throw new Error('DIAGNOSTIC_WEB_APP_URL must be the diagnostic Apps Script /exec URL.');
  }
  if (!/^[A-Za-z0-9_-]{1,128}$/.test(uid)) {
    throw new Error('DIAGNOSTIC_UID has an invalid format.');
  }
  if (DIAGNOSTIC_ALLOWED_SYSTEM_TYPES.indexOf(systemType) < 0) {
    throw new Error('DIAGNOSTIC_SYSTEM_TYPE must be diesel, solar, or equivalent_hybrid.');
  }

  const file = DriveApp.getFileById(driveFileId);
  const blob = file.getBlob();
  const bytes = blob.getBytes();
  if (!bytes || bytes.length === 0) throw new Error('The selected Drive file is empty.');
  if (bytes.length > DIAGNOSTIC_UPLOAD_MAX_BYTES) {
    throw new Error('The selected file exceeds the diagnostic bridge 15 MiB limit.');
  }

  const configuredName = props.getProperty('DIAGNOSTIC_FILE_NAME');
  const sourceFileName = String(configuredName || file.getName()).trim();
  if (!sourceFileName.toLowerCase().endsWith('.saqia')) {
    throw new Error('The selected Drive file must have a .saqia extension. The file was not renamed or modified.');
  }

  // The diagnostic bridge accepts only canonical backup names. Preserve the
  // original Drive filename and bytes; normalize only the request filename.
  const acceptedName = /^(?:base_snapshot|base_[\p{L}\p{N}][\p{L}\p{N}._-]{0,80}|archive_[\p{L}\p{N}][\p{L}\p{N}._-]{0,120})\.saqia$/u;
  const fileName = acceptedName.test(sourceFileName)
    ? sourceFileName
    : 'base_diagnostic_' + driveFileId + '.saqia';

  const digest = Utilities.computeDigest(Utilities.DigestAlgorithm.SHA_256, bytes);
  const sha256 = digest.map(function (b) {
    const n = b < 0 ? b + 256 : b;
    return (n < 16 ? '0' : '') + n.toString(16);
  }).join('');

  const payload = {
    action: 'upload',
    uid: uid,
    systemType: systemType,
    fileName: fileName,
    fileBase64: Utilities.base64Encode(bytes),
    sha256: sha256
  };

  console.log(JSON.stringify({
    event: 'diagnostic_upload_started',
    sourceFileName: sourceFileName,
    bridgeFileName: fileName,
    sizeBytes: bytes.length,
    sha256: sha256,
    systemType: systemType
  }));

  const response = UrlFetchApp.fetch(url, {
    method: 'post',
    contentType: 'application/json',
    payload: JSON.stringify(payload),
    followRedirects: true,
    muteHttpExceptions: true
  });

  const responseText = response.getContentText();
  let result;
  try {
    result = JSON.parse(responseText);
  } catch (error) {
    console.error(JSON.stringify({
      event: 'diagnostic_upload_invalid_response',
      httpStatus: response.getResponseCode(),
      responsePrefix: responseText.slice(0, 500)
    }));
    throw new Error('Diagnostic endpoint returned a non-JSON response. Check the diagnostic deployment URL and Apps Script Executions.');
  }

  // Never log the UID, Base64 payload, or backup contents.
  console.log(JSON.stringify({
    event: 'diagnostic_upload_result',
    httpStatus: response.getResponseCode(),
    status: result.status || null,
    code: result.code || null,
    stage: result.stage || null,
    requestId: result.requestId || null,
    sourceFileName: sourceFileName,
    fileName: result.fileName || fileName,
    sizeBytes: result.sizeBytes || bytes.length,
    verified: result.verified === true,
    sha256: result.sha256 || sha256,
    diagnosticErrorName: result.diagnosticDetails && result.diagnosticDetails.errorName || null,
    diagnosticMessage: result.diagnosticDetails && result.diagnosticDetails.message || null,
    diagnosticStack: result.diagnosticDetails && result.diagnosticDetails.stack || null
  }));

  if (result.status !== 'success') {
    throw new Error(
      'Diagnostic upload failed: stage=' + (result.stage || 'unknown') +
      ', code=' + (result.code || 'unknown') +
      ', requestId=' + (result.requestId || 'not provided') +
      ', serverMessage=' + (result.diagnosticDetails && result.diagnosticDetails.message || 'not provided') +
      '. See diagnosticStack in this client execution log.'
    );
  }

  return result;
}

function requiredDiagnosticProperty_(props, key) {
  const value = props.getProperty(key);
  if (!value || !String(value).trim()) {
    throw new Error('Missing Script Property: ' + key);
  }
  return String(value).trim();
}
