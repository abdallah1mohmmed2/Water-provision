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
 *   CENTRAL_BINDINGS_SPREADSHEET_ID
 *
 * The spreadsheet is an administrator-controlled ownership registry.
 * Sheet: StationBindings; columns A-C: stationUuid, uid, systemType.
 */

const CONFIG = Object.freeze({
  firebaseProjectId: 'manzoma-ststion',
  rootFolderName: 'App_Central_Backups',
  maxFileBytes: 20 * 1024 * 1024,
  maxArchiveCount: 10,
  baseFileName: 'base_snapshot.saqia',
  archiveFolderName: 'archives',
  bindingsSheetName: 'StationBindings',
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
    const bindingsSpreadsheetId = requiredProperty_(
      props, 'CENTRAL_BINDINGS_SPREADSHEET_ID'
    );

    const action = String(request.action || 'upload');
    const idToken = String(request.idToken || '').trim();
    if (!idToken || idToken.length > 10000) throw new Error('MISSING_ID_TOKEN');

    // Resolve the account before reading any client-supplied station identity.
    const user = verifyFirebaseIdToken_(idToken, apiKey);

    // A clean second device has no trusted local station UUID yet. It must ask
    // the server for the account's existing identity before initializing DB.
    if (action === 'getStationBinding') {
      const binding = lookupStationBindingByUid_(
        bindingsSpreadsheetId, user.uid
      );
      return jsonOutput_({
        status: 'success',
        stationUuid: binding.stationUuid,
        systemType: binding.systemType,
      });
    }

    const stationUuid = validateUuid_(request.stationUuid);
    const systemType = validateSystemType_(request.systemType);

    // Only the first authenticated upload may claim a previously unbound
    // station. Reads and downloads must never create ownership records.
    if (action === 'upload') {
      const binding = findOrCreateStationBinding_(
        bindingsSpreadsheetId, stationUuid, systemType, user.uid
      );
      assertStationAccess_(binding, stationUuid, systemType, user.uid);
    } else {
      const binding = lookupStationBindingByUid_(
        bindingsSpreadsheetId, user.uid
      );
      if (binding.stationUuid !== stationUuid ||
          binding.systemType !== systemType) {
        throw new Error('STATION_NOT_AUTHORIZED');
      }
    }

    // Drive configuration is needed only after the account and station
    // identity have been resolved; getStationBinding itself does not use Drive.
    const rootFolderId = requiredProperty_(props, 'CENTRAL_ROOT_FOLDER_ID');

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

function lookupStationBindingByUid_(spreadsheetId, uid) {
  let spreadsheet;
  try {
    spreadsheet = SpreadsheetApp.openById(spreadsheetId);
  } catch (error) {
    throw new Error('STATION_REGISTRY_UNAVAILABLE');
  }
  const sheet = spreadsheet.getSheetByName(CONFIG.bindingsSheetName);
  if (!sheet || sheet.getLastRow() < 2) {
    throw new Error('STATION_BINDING_NOT_FOUND');
  }
  const headers = sheet.getRange(1, 1, 1, 3).getDisplayValues()[0]
    .map(function(value) { return String(value || '').trim(); });
  if (headers[0] !== 'stationUuid' || headers[1] !== 'uid' ||
      headers[2] !== 'systemType') {
    throw new Error('STATION_REGISTRY_INVALID_HEADERS');
  }
  const rows = sheet.getRange(2, 1, sheet.getLastRow() - 1, 3).getDisplayValues();
  let match = null;
  for (let i = 0; i < rows.length; i++) {
    if (String(rows[i][1] || '').trim() !== uid) continue;
    if (match !== null) throw new Error('STATION_REGISTRY_DUPLICATE');
    match = {
      stationUuid: validateUuid_(rows[i][0]),
      systemType: validateSystemType_(rows[i][2]),
    };
  }
  if (match === null) throw new Error('STATION_BINDING_NOT_FOUND');
  return match;
}

function findOrCreateStationBinding_(spreadsheetId, stationUuid, systemType, uid) {
  const lock = LockService.getScriptLock();
  if (!lock.tryLock(20000)) throw new Error('STATION_BINDING_BUSY');
  try {
    let spreadsheet;
    try {
      spreadsheet = SpreadsheetApp.openById(spreadsheetId);
    } catch (error) {
      throw new Error('STATION_REGISTRY_UNAVAILABLE');
    }
    const sheet = spreadsheet.getSheetByName(CONFIG.bindingsSheetName);
    if (!sheet) throw new Error('STATION_REGISTRY_UNAVAILABLE');

    // Initialize only a truly empty sheet. Never overwrite unexpected headers.
    if (sheet.getLastRow() === 0) {
      sheet.getRange(1, 1, 1, 3).setValues([[
        'stationUuid', 'uid', 'systemType'
      ]]);
    }
    const headers = sheet.getRange(1, 1, 1, 3).getDisplayValues()[0]
      .map(function(value) { return String(value || '').trim(); });
    if (headers[0] !== 'stationUuid' || headers[1] !== 'uid' ||
        headers[2] !== 'systemType') {
      throw new Error('STATION_REGISTRY_INVALID_HEADERS');
    }

    const lastRow = sheet.getLastRow();
    const rows = lastRow >= 2 ?
      sheet.getRange(2, 1, lastRow - 1, 3).getDisplayValues() : [];
    let stationRow = -1;
    let uidRow = -1;

    for (let i = 0; i < rows.length; i++) {
      const rowUuid = String(rows[i][0] || '').trim().toLowerCase();
      const rowUid = String(rows[i][1] || '').trim();
      if (rowUuid === stationUuid) {
        if (stationRow !== -1) throw new Error('STATION_REGISTRY_DUPLICATE');
        stationRow = i;
      }
      if (rowUid === uid) {
        if (uidRow !== -1) throw new Error('STATION_REGISTRY_DUPLICATE');
        uidRow = i;
      }
    }

    // Existing bindings are immutable from the client. A matching pair is
    // accepted; any attempt to switch UID, UUID, or system type is rejected.
    if (stationRow !== -1) {
      const row = rows[stationRow];
      if (String(row[1] || '').trim() !== uid ||
          String(row[2] || '').trim() !== systemType) {
        throw new Error('STATION_NOT_AUTHORIZED');
      }
      if (uidRow !== stationRow) throw new Error('STATION_REGISTRY_DUPLICATE');
      return { uid: uid, systemType: systemType };
    }

    // One Firebase account may claim only one station. Do not auto-migrate or
    // overwrite an existing administrative binding.
    if (uidRow !== -1) throw new Error('STATION_NOT_AUTHORIZED');

    // First successful authenticated request claims the station. UUIDv4 is
    // generated locally and persisted in SQLite; the claim is server-side.
    sheet.appendRow([stationUuid, uid, systemType]);
    SpreadsheetApp.flush();
    return { uid: uid, systemType: systemType };
  } finally {
    lock.releaseLock();
  }
}

function assertStationAccess_(binding, stationUuid, systemType, uid) {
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
    'STATION_NOT_AUTHORIZED', 'STATION_REGISTRY_UNAVAILABLE',
    'STATION_BINDING_BUSY', 'STATION_REGISTRY_INVALID_HEADERS',
    'STATION_BINDING_NOT_FOUND',
    'STATION_REGISTRY_DUPLICATE', 'STATION_REGISTRY_INVALID_ROW',
    'MISSING_CONFIG_FIREBASE_WEB_API_KEY',
    'MISSING_CONFIG_CENTRAL_ROOT_FOLDER_ID',
    'MISSING_CONFIG_CENTRAL_BINDINGS_SPREADSHEET_ID',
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
    STATION_BINDING_NOT_FOUND: 'No station is registered for this Firebase account yet',
    STATION_BINDING_BUSY: 'Another station registration is in progress; retry shortly',
    STATION_REGISTRY_INVALID_HEADERS: 'Central station registry headers are invalid',
    STATION_REGISTRY_UNAVAILABLE: 'Central station registry is unavailable or not configured correctly',
    STATION_REGISTRY_DUPLICATE: 'Central station registry contains duplicate station UUID rows',
    STATION_REGISTRY_INVALID_ROW: 'Central station registry contains an invalid station row',
    MISSING_CONFIG_FIREBASE_WEB_API_KEY: 'Central bridge is missing Firebase API key configuration',
    MISSING_CONFIG_CENTRAL_ROOT_FOLDER_ID: 'Central bridge is missing Drive root folder configuration',
    MISSING_CONFIG_CENTRAL_BINDINGS_SPREADSHEET_ID: 'Central bridge is missing station registry spreadsheet configuration',
    INTERNAL_ERROR: 'Central backup service error',
  };
  return messages[code] || messages.INTERNAL_ERROR;
}

function jsonOutput_(value) {
  return ContentService.createTextOutput(JSON.stringify(value))
    .setMimeType(ContentService.MimeType.JSON);
}
