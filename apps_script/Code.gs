/**
 * منظومة السقيا — Central Backup Bridge (Google Apps Script)
 *
 * Secure storage layout:
 * App_Central_Backups/<uid_<Firebase UID>>/<station UUID>/<system type>/
 *   base_snapshot.saqia
 *   archives/archive_<timestamp-or-id>.saqia
 *
 * Required Script Properties (never commit secrets):
 *   FIREBASE_WEB_API_KEY
 *   CENTRAL_ROOT_FOLDER_ID
 *   STATION_BINDINGS_JSON
 *
 * STATION_BINDINGS_JSON example:
 * {
 *   "01234567-89ab-cdef-0123-456789abcdef": {
 *     "uid": "Firebase Authentication UID",
 *     "systemType": "equivalent_hybrid"
 *   }
 * }
 */

const CONFIG = Object.freeze({
  firebaseProjectId: 'manzoma-ststion',
  rootFolderName: 'App_Central_Backups',
  maxFileBytes: 20 * 1024 * 1024,
  maxArchiveCount: 10,
  baseFileName: 'base_snapshot.saqia',
  archiveFolderName: 'archives',
  systemTypes: ['diesel', 'solar', 'equivalent_hybrid'],
});

function doGet() {
  // Health check only. Never accept Firebase ID tokens in URL query strings.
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
    if (!request || typeof request !== 'object' || Array.isArray(request)) {
      throw new Error('INVALID_REQUEST');
    }

    const props = PropertiesService.getScriptProperties();
    const apiKey = requiredProperty_(props, 'FIREBASE_WEB_API_KEY');
    const rootFolderId = requiredProperty_(props, 'CENTRAL_ROOT_FOLDER_ID');
    const bindings = parseBindings_(
      requiredProperty_(props, 'STATION_BINDINGS_JSON')
    );

    const stationUuid = validateUuid_(request.stationUuid);
    const systemType = validateSystemType_(request.systemType);
    const idToken = String(request.idToken || '').trim();
    if (!idToken || idToken.length > 10000) throw new Error('MISSING_ID_TOKEN');

    // Verify token with Firebase Auth, then enforce the server-side station
    // ownership binding. A client cannot register or change its own binding.
    const user = verifyFirebaseIdToken_(idToken, apiKey);
    assertStationAccess_(bindings, stationUuid, systemType, user.uid);

    const action = String(request.action || 'upload');
    if (action === 'upload') {
      const fileName = validateBackupFileName_(
        request.fileName || CONFIG.baseFileName, true
      );
      const bytes = decodeBackup_(request.fileBase64);
      if (!lock.tryLock(20000)) throw new Error('BACKUP_BUSY');
      try {
        return handleUpload_(
          rootFolderId, user.uid, stationUuid, systemType, fileName, bytes
        );
      } finally {
        lock.releaseLock();
      }
    }

    if (action === 'download') {
      const fileName = validateBackupFileName_(
        request.fileName || CONFIG.baseFileName, false
      );
      return handleDownload_(
        rootFolderId, user.uid, stationUuid, systemType, fileName
      );
    }

    if (action === 'downloadLatestArchive') {
      return handleDownloadLatestArchive_(
        rootFolderId, user.uid, stationUuid, systemType
      );
    }

    if (action === 'listArchives') {
      return handleListArchives_(
        rootFolderId, user.uid, stationUuid, systemType
      );
    }

    throw new Error('UNSUPPORTED_ACTION');
  } catch (error) {
    const code = safeErrorCode_(error);
    console.error('Central backup request rejected: ' + code);
    return jsonOutput_({
      status: 'error',
      message: publicErrorMessage_(code),
    });
  }
}

/* -------------------- Authentication and authorization ---------------- */

function verifyFirebaseIdToken_(idToken, apiKey) {
  const url =
    'https://identitytoolkit.googleapis.com/v1/accounts:lookup?key=' +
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
  const payload = JSON.parse(response.getContentText());
  if (!payload.users || payload.users.length !== 1 ||
      !payload.users[0].localId || payload.users[0].disabled === true) {
    throw new Error('FIREBASE_USER_INVALID');
  }
  return { uid: String(payload.users[0].localId) };
}

function assertStationAccess_(bindings, stationUuid, systemType, uid) {
  const binding = bindings[stationUuid];
  if (!binding || binding.uid !== uid ||
      binding.systemType !== systemType) {
    throw new Error('STATION_NOT_AUTHORIZED');
  }
}

/* ------------------------------ Validation ----------------------------- */

function validateUuid_(value) {
  const uuid = String(value || '').trim().toLowerCase();
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(uuid)) {
    throw new Error('INVALID_STATION_ID');
  }
  return uuid;
}

function validateSystemType_(value) {
  const type = String(value || '').trim();
  if (CONFIG.systemTypes.indexOf(type) === -1) {
    throw new Error('INVALID_SYSTEM_TYPE');
  }
  return type;
}

function validateBackupFileName_(value, forUpload) {
  const name = String(value || '').trim();
  if (name === CONFIG.baseFileName) return name;
  // Archive names are deliberately constrained to a single flat filename.
  if (/^archive_[A-Za-z0-9][A-Za-z0-9._-]{0,100}\.saqia$/.test(name)) {
    return name;
  }
  throw new Error('INVALID_FILE_NAME');
}

function decodeBackup_(value) {
  if (typeof value !== 'string' || !value) throw new Error('EMPTY_BACKUP');
  // Reject oversized base64 before allocating the decoded byte array.
  const estimated = Math.floor(value.length * 3 / 4);
  if (estimated <= 0 || estimated > CONFIG.maxFileBytes + 2) {
    throw new Error('BACKUP_TOO_LARGE');
  }
  let bytes;
  try {
    bytes = Utilities.base64Decode(value);
  } catch (error) {
    throw new Error('INVALID_BASE64');
  }
  if (!bytes || bytes.length === 0) throw new Error('EMPTY_BACKUP');
  if (bytes.length > CONFIG.maxFileBytes) throw new Error('BACKUP_TOO_LARGE');
  return bytes;
}

/* ------------------------------ Drive layout ---------------------------- */

function getRootFolder_(rootFolderId) {
  if (rootFolderId) return DriveApp.getFolderById(rootFolderId);
  // Kept as a defensive fallback for manual administration; normal deployment
  // must configure CENTRAL_ROOT_FOLDER_ID explicitly.
  const matches = DriveApp.getFoldersByName(CONFIG.rootFolderName);
  return matches.hasNext() ? matches.next() :
    DriveApp.createFolder(CONFIG.rootFolderName);
}

function getOrCreateFolder_(parent, name) {
  const matches = parent.getFoldersByName(name);
  return matches.hasNext() ? matches.next() : parent.createFolder(name);
}

function getStationTypeFolder_(rootFolderId, uid, stationUuid, systemType) {
  const root = getRootFolder_(rootFolderId);
  const userFolder = getOrCreateFolder_(root, 'uid_' + uid);
  const stationFolder = getOrCreateFolder_(userFolder, stationUuid);
  return getOrCreateFolder_(stationFolder, systemType);
}

function getArchiveFolder_(stationTypeFolder) {
  return getOrCreateFolder_(stationTypeFolder, CONFIG.archiveFolderName);
}

/* -------------------------------- Upload -------------------------------- */

function handleUpload_(rootId, uid, stationUuid, systemType, fileName, bytes) {
  const stationFolder = getStationTypeFolder_(
    rootId, uid, stationUuid, systemType
  );
  const isArchive = fileName.indexOf('archive_') === 0;
  const targetFolder = isArchive ?
    getArchiveFolder_(stationFolder) : stationFolder;

  // Save first, verify exact byte count, then retire old copies.
  const blob = Utilities.newBlob(
    bytes, 'application/octet-stream', fileName
  );
  const newFile = targetFolder.createFile(blob);
  if (newFile.getSize() !== bytes.length) {
    newFile.setTrashed(true);
    throw new Error('DRIVE_SIZE_MISMATCH');
  }

  if (isArchive) {
    enforceArchiveRetention_(targetFolder);
  } else {
    trashOlderSameNameFiles_(targetFolder, fileName, newFile.getId());
  }

  return jsonOutput_({
    status: 'success',
    fileId: newFile.getId(),
    fileName: newFile.getName(),
    sizeBytes: newFile.getSize(),
    stationUuid: stationUuid,
    systemType: systemType,
    updatedAt: newFile.getLastUpdated().toISOString(),
    archived: isArchive,
  });
}

function trashOlderSameNameFiles_(folder, fileName, keepId) {
  const iterator = folder.getFilesByName(fileName);
  while (iterator.hasNext()) {
    const file = iterator.next();
    if (file.getId() !== keepId) file.setTrashed(true);
  }
}

function enforceArchiveRetention_(folder) {
  const iterator = folder.getFiles();
  const files = [];
  while (iterator.hasNext()) files.push(iterator.next());
  files.sort(function(a, b) {
    return b.getLastUpdated().getTime() - a.getLastUpdated().getTime();
  });
  for (let i = CONFIG.maxArchiveCount; i < files.length; i++) {
    files[i].setTrashed(true);
  }
}

/* ------------------------------- Restore -------------------------------- */

function handleDownload_(rootId, uid, stationUuid, systemType, fileName) {
  const stationFolder = getStationTypeFolder_(
    rootId, uid, stationUuid, systemType
  );
  const folder = fileName.indexOf('archive_') === 0 ?
    getArchiveFolder_(stationFolder) : stationFolder;
  const matches = folder.getFilesByName(fileName);
  const file = newestFile_(matches);
  if (!file) {
    return jsonOutput_({
      status: 'not_found',
      stationUuid: stationUuid,
      systemType: systemType,
      fileName: fileName,
    });
  }
  return downloadResponse_(file, stationUuid, systemType);
}

function handleDownloadLatestArchive_(rootId, uid, stationUuid, systemType) {
  const stationFolder = getStationTypeFolder_(
    rootId, uid, stationUuid, systemType
  );
  const archiveFolder = getArchiveFolder_(stationFolder);
  const iterator = archiveFolder.getFiles();
  const files = [];
  while (iterator.hasNext()) files.push(iterator.next());
  const file = newestFile_(files);
  if (!file) {
    return jsonOutput_({
      status: 'not_found',
      stationUuid: stationUuid,
      systemType: systemType,
      fileName: null,
    });
  }
  return downloadResponse_(file, stationUuid, systemType);
}

function handleListArchives_(rootId, uid, stationUuid, systemType) {
  const stationFolder = getStationTypeFolder_(
    rootId, uid, stationUuid, systemType
  );
  const archiveFolder = getArchiveFolder_(stationFolder);
  const iterator = archiveFolder.getFiles();
  const files = [];
  while (iterator.hasNext()) files.push(iterator.next());
  files.sort(function(a, b) {
    return b.getLastUpdated().getTime() - a.getLastUpdated().getTime();
  });
  return jsonOutput_({
    status: 'success',
    stationUuid: stationUuid,
    systemType: systemType,
    archives: files.slice(0, CONFIG.maxArchiveCount).map(function(file) {
      return {
        fileId: file.getId(),
        fileName: file.getName(),
        sizeBytes: file.getSize(),
        lastUpdated: file.getLastUpdated().toISOString(),
      };
    }),
  });
}

function downloadResponse_(file, stationUuid, systemType) {
  if (file.getSize() > CONFIG.maxFileBytes) {
    throw new Error('BACKUP_TOO_LARGE');
  }
  const base64 = Utilities.base64Encode(file.getBlob().getBytes());
  return jsonOutput_({
    status: 'success',
    fileId: file.getId(),
    fileName: file.getName(),
    fileBase64: base64,
    sizeBytes: file.getSize(),
    stationUuid: stationUuid,
    systemType: systemType,
    lastUpdated: file.getLastUpdated().toISOString(),
  });
}

function newestFile_(iterator) {
  let newest = null;
  while (iterator.hasNext()) {
    const file = iterator.next();
    if (!newest ||
        file.getLastUpdated().getTime() > newest.getLastUpdated().getTime()) {
      newest = file;
    }
  }
  return newest;
}

/* ------------------------------- Settings ------------------------------- */

function parseBindings_(raw) {
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch (error) {
    throw new Error('INVALID_STATION_BINDINGS');
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new Error('INVALID_STATION_BINDINGS');
  }
  // This deployment is intentionally licensed for one application user and
  // one station only. Fail closed if an administrator adds extra bindings.
  if (Object.keys(parsed).length !== 1) {
    throw new Error('INVALID_STATION_BINDINGS');
  }
  const normalized = {};
  Object.keys(parsed).forEach(function(uuid) {
    const key = String(uuid).toLowerCase();
    const binding = parsed[uuid];
    if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(key) ||
        !binding || typeof binding.uid !== 'string' || !binding.uid.trim() ||
        CONFIG.systemTypes.indexOf(binding.systemType) === -1) {
      throw new Error('INVALID_STATION_BINDINGS');
    }
    normalized[key] = {
      uid: binding.uid.trim(),
      systemType: binding.systemType,
    };
  });
  return normalized;
}

function requiredProperty_(props, key) {
  const value = props.getProperty(key);
  if (!value || !value.trim()) throw new Error('MISSING_CONFIG_' + key);
  return value.trim();
}

function safeErrorCode_(error) {
  const code = error && error.message ? String(error.message) : '';
  const known = [
    'EMPTY_REQUEST', 'INVALID_REQUEST', 'UNSUPPORTED_ACTION',
    'INVALID_STATION_ID', 'INVALID_SYSTEM_TYPE', 'INVALID_FILE_NAME',
    'MISSING_ID_TOKEN', 'EMPTY_BACKUP', 'INVALID_BASE64',
    'BACKUP_TOO_LARGE', 'BACKUP_BUSY', 'DRIVE_SIZE_MISMATCH',
    'FIREBASE_TOKEN_REJECTED', 'FIREBASE_USER_INVALID',
    'STATION_NOT_AUTHORIZED', 'INVALID_STATION_BINDINGS',
    'MISSING_CONFIG_FIREBASE_WEB_API_KEY',
    'MISSING_CONFIG_CENTRAL_ROOT_FOLDER_ID',
    'MISSING_CONFIG_STATION_BINDINGS_JSON',
  ];
  return known.indexOf(code) >= 0 ? code : 'INTERNAL_ERROR';
}

function publicErrorMessage_(code) {
  const messages = {
    EMPTY_REQUEST: 'Request body is missing',
    INVALID_REQUEST: 'Invalid request body',
    UNSUPPORTED_ACTION: 'Unsupported action',
    INVALID_STATION_ID: 'Invalid station UUID',
    INVALID_SYSTEM_TYPE: 'Unsupported system type',
    INVALID_FILE_NAME: 'Invalid backup file name',
    MISSING_ID_TOKEN: 'Unauthorized: Firebase token is required',
    EMPTY_BACKUP: 'Backup payload is empty',
    INVALID_BASE64: 'Backup payload is not valid base64',
    BACKUP_TOO_LARGE: 'Backup exceeds the 20 MiB file limit',
    BACKUP_BUSY: 'Another central backup operation is in progress',
    DRIVE_SIZE_MISMATCH: 'Drive did not store the complete backup',
    FIREBASE_TOKEN_REJECTED: 'Unauthorized: Firebase token is invalid, expired, or from another project',
    FIREBASE_USER_INVALID: 'Firebase user is unavailable or disabled',
    STATION_NOT_AUTHORIZED: 'Firebase user is not authorized for this station and system type',
    INVALID_STATION_BINDINGS: 'Central station authorization configuration is invalid',
    MISSING_CONFIG_FIREBASE_WEB_API_KEY: 'Central bridge is missing Firebase API key configuration',
    MISSING_CONFIG_CENTRAL_ROOT_FOLDER_ID: 'Central bridge is missing Drive root folder configuration',
    MISSING_CONFIG_STATION_BINDINGS_JSON: 'Central bridge is missing station authorization configuration',
    INTERNAL_ERROR: 'Central backup service error',
  };
  return messages[code] || messages.INTERNAL_ERROR;
}

function jsonOutput_(value) {
  return ContentService.createTextOutput(JSON.stringify(value))
    .setMimeType(ContentService.MimeType.JSON);
}
