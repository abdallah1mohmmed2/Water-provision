/**
 * منظومة السقيا — Central encrypted backup bridge.
 *
 * Deploy as a Web App executing as the script owner. Anyone may reach the
 * endpoint, but every upload is authenticated with Firebase Auth and must
 * match an administrator-provisioned station binding.
 *
 * Required Script Properties:
 *   FIREBASE_WEB_API_KEY       Web API key for Firebase project manzoma-ststion
 *   CENTRAL_ROOT_FOLDER_ID    ID of the owner's central Drive root folder
 *   STATION_BINDINGS_JSON     {"station-uuid":{"uid":"firebase-uid","systemType":"diesel"}}
 *
 * Never put service-account credentials, owner OAuth tokens, or secrets in the
 * APK/repository. The Firebase Web API key is a project identifier, not an
 * Admin SDK credential; keep it in Script Properties as configuration.
 */

const CONFIG = Object.freeze({
  firebaseProjectId: 'manzoma-ststion',
  maxUploadBytes: 20 * 1024 * 1024,
  acceptedSystemTypes: ['diesel', 'solar', 'equivalent_hybrid'],
  expectedFileName: 'base_snapshot.saqia',
  actionUpload: 'upload',
});

function doGet() {
  return jsonOutput_({
    status: 'success',
    service: 'saqia-central-backup',
    message: 'Central backup bridge is online.',
  });
}

function doPost(e) {
  const lock = LockService.getScriptLock();
  try {
    if (!e || !e.postData || !e.postData.contents) {
      throw new Error('EMPTY_REQUEST');
    }

    const request = JSON.parse(e.postData.contents);
    if (!request || request.action !== CONFIG.actionUpload) {
      throw new Error('UNSUPPORTED_ACTION');
    }

    const properties = PropertiesService.getScriptProperties();
    const apiKey = requiredProperty_(properties, 'FIREBASE_WEB_API_KEY');
    const rootFolderId = requiredProperty_(properties, 'CENTRAL_ROOT_FOLDER_ID');
    const bindings = parseBindings_(
      requiredProperty_(properties, 'STATION_BINDINGS_JSON')
    );

    const stationUuid = String(request.stationUuid || '').trim().toLowerCase();
    const systemType = String(request.systemType || '').trim();
    const fileName = String(request.fileName || '').trim();
    const idToken = String(request.idToken || '').trim();
    const fileBase64 = String(request.fileBase64 || '').trim();

    if (!isUuid_(stationUuid)) throw new Error('INVALID_STATION_ID');
    if (CONFIG.acceptedSystemTypes.indexOf(systemType) === -1) {
      throw new Error('INVALID_SYSTEM_TYPE');
    }
    if (fileName !== CONFIG.expectedFileName) throw new Error('INVALID_FILE_NAME');
    if (!idToken || idToken.length > 10000) throw new Error('MISSING_ID_TOKEN');
    if (!fileBase64) throw new Error('EMPTY_BACKUP');

    // Verify the Firebase ID token with the Firebase Auth REST API belonging
    // to the configured project. This validates token signature/expiry.
    const firebaseUser = verifyFirebaseIdToken_(idToken, apiKey);
    const binding = bindings[stationUuid];
    if (!binding ||
        binding.uid !== firebaseUser.localId ||
        binding.systemType !== systemType) {
      throw new Error('STATION_NOT_AUTHORIZED');
    }

    // Decode only after authentication and enforce a conservative payload cap.
    const estimatedBytes = Math.floor(fileBase64.length * 3 / 4);
    if (estimatedBytes <= 0 || estimatedBytes > CONFIG.maxUploadBytes + 2) {
      throw new Error('BACKUP_TOO_LARGE');
    }
    const bytes = Utilities.base64Decode(fileBase64);
    if (!bytes || bytes.length === 0 || bytes.length > CONFIG.maxUploadBytes) {
      throw new Error('BACKUP_SIZE_INVALID');
    }

    if (!lock.tryLock(20000)) throw new Error('BACKUP_BUSY');
    try {
      const stationFolder = getOrCreateStationFolder_(
        rootFolderId, firebaseUser.localId, stationUuid, systemType
      );
      const blob = Utilities.newBlob(
        bytes, 'application/octet-stream', CONFIG.expectedFileName
      );
      // Create and verify the replacement before retiring the previous copy.
      const newFile = stationFolder.createFile(blob);
      if (newFile.getSize() !== bytes.length) {
        newFile.setTrashed(true);
        throw new Error('DRIVE_SIZE_MISMATCH');
      }

      const oldFiles = stationFolder.getFilesByName(CONFIG.expectedFileName);
      while (oldFiles.hasNext()) {
        const oldFile = oldFiles.next();
        if (oldFile.getId() !== newFile.getId()) oldFile.setTrashed(true);
      }

      return jsonOutput_({
        status: 'success',
        fileId: newFile.getId(),
        fileName: CONFIG.expectedFileName,
        sizeBytes: newFile.getSize(),
      });
    } finally {
      lock.releaseLock();
    }
  } catch (error) {
    // Return a stable machine-readable error; never echo tokens or payloads.
    const code = safeErrorCode_(error);
    console.error('Central backup rejected: ' + code);
    return jsonOutput_({ status: 'error', message: publicErrorMessage_(code) });
  }
}

function verifyFirebaseIdToken_(idToken, apiKey) {
  const url = 'https://identitytoolkit.googleapis.com/v1/accounts:lookup?key=' +
    encodeURIComponent(apiKey);
  const response = UrlFetchApp.fetch(url, {
    method: 'post',
    contentType: 'application/json',
    payload: JSON.stringify({ idToken: idToken }),
    muteHttpExceptions: true,
  });
  if (response.getResponseCode() !== 200) {
    throw new Error('FIREBASE_TOKEN_REJECTED');
  }
  const body = JSON.parse(response.getContentText());
  if (!body.users || body.users.length !== 1 ||
      !body.users[0].localId || body.users[0].disabled === true) {
    throw new Error('FIREBASE_USER_INVALID');
  }
  return { localId: String(body.users[0].localId) };
}

function getOrCreateStationFolder_(rootFolderId, uid, stationUuid, systemType) {
  const root = DriveApp.getFolderById(rootFolderId);
  const userFolder = getOrCreateChildFolder_(root, 'uid_' + uid);
  const stationFolder = getOrCreateChildFolder_(userFolder, stationUuid);
  // Type is part of the immutable binding; keep a type-specific subfolder too.
  return getOrCreateChildFolder_(stationFolder, systemType);
}

function getOrCreateChildFolder_(parent, name) {
  const folders = parent.getFoldersByName(name);
  return folders.hasNext() ? folders.next() : parent.createFolder(name);
}

function parseBindings_(raw) {
  const parsed = JSON.parse(raw);
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new Error('INVALID_STATION_BINDINGS');
  }
  return parsed;
}

function requiredProperty_(properties, key) {
  const value = properties.getProperty(key);
  if (!value || !value.trim()) throw new Error('MISSING_CONFIG_' + key);
  return value.trim();
}

function isUuid_(value) {
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(value);
}

function safeErrorCode_(error) {
  const message = error && error.message ? String(error.message) : '';
  const known = [
    'EMPTY_REQUEST', 'UNSUPPORTED_ACTION', 'INVALID_STATION_ID',
    'INVALID_SYSTEM_TYPE', 'INVALID_FILE_NAME', 'MISSING_ID_TOKEN',
    'EMPTY_BACKUP', 'STATION_NOT_AUTHORIZED', 'BACKUP_TOO_LARGE',
    'BACKUP_SIZE_INVALID', 'BACKUP_BUSY', 'DRIVE_SIZE_MISMATCH',
    'FIREBASE_TOKEN_REJECTED', 'FIREBASE_USER_INVALID',
    'INVALID_STATION_BINDINGS', 'MISSING_CONFIG_FIREBASE_WEB_API_KEY',
    'MISSING_CONFIG_CENTRAL_ROOT_FOLDER_ID',
    'MISSING_CONFIG_STATION_BINDINGS_JSON',
  ];
  if (known.indexOf(message) !== -1) return message;
  return 'INTERNAL_ERROR';
}

function publicErrorMessage_(code) {
  const messages = {
    EMPTY_REQUEST: 'Empty request',
    UNSUPPORTED_ACTION: 'Unsupported action',
    INVALID_STATION_ID: 'Invalid station ID',
    INVALID_SYSTEM_TYPE: 'Invalid system type',
    INVALID_FILE_NAME: 'Invalid backup file name',
    MISSING_ID_TOKEN: 'Missing Firebase authentication token',
    EMPTY_BACKUP: 'Backup payload is empty',
    STATION_NOT_AUTHORIZED: 'Firebase user is not authorized for this station and system type',
    BACKUP_TOO_LARGE: 'Backup exceeds the 20 MiB upload limit',
    BACKUP_SIZE_INVALID: 'Backup size is invalid',
    BACKUP_BUSY: 'Another central backup is being processed',
    DRIVE_SIZE_MISMATCH: 'Drive did not store the complete backup',
    FIREBASE_TOKEN_REJECTED: 'Unauthorized: Firebase token is invalid, expired, or belongs to another Firebase project',
    FIREBASE_USER_INVALID: 'Firebase user is unavailable or disabled',
    INVALID_STATION_BINDINGS: 'Central station authorization configuration is invalid',
    MISSING_CONFIG_FIREBASE_WEB_API_KEY: 'Central bridge is not configured: Firebase API key',
    MISSING_CONFIG_CENTRAL_ROOT_FOLDER_ID: 'Central bridge is not configured: Drive root folder',
    MISSING_CONFIG_STATION_BINDINGS_JSON: 'Central bridge is not configured: station authorization',
    INTERNAL_ERROR: 'Central backup service error',
  };
  return messages[code] || messages.INTERNAL_ERROR;
}

function jsonOutput_(value) {
  return ContentService
    .createTextOutput(JSON.stringify(value))
    .setMimeType(ContentService.MimeType.JSON);
}
