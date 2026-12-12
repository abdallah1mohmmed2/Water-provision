/**
 * منظومة السقيا — Central Backup Diagnostic Bridge (isolated Google Apps Script project)
 *
 * Account-first Drive layout:
 * App_Central_Backups/<station name> — uid_<short UID>/<system type>/
 *   base_<station name>.saqia
 *   archives/archive_<station name>_<timestamp>.saqia
 * The full Firebase UID is retained in the account folder description for lookup.
 * Legacy uid_<Firebase UID> folders remain readable and are renamed in place on upload.
 * Legacy base_snapshot.saqia files remain readable.
 *
 * Required Script Property: CENTRAL_DIAGNOSTIC_ROOT_FOLDER_ID
 *
 * The app sends the UID of the Firebase account currently signed in.
 * The bridge uses it only as the account folder namespace. It does not verify
 * Firebase ID tokens, call Identity Toolkit, or use a station binding sheet.
 * Any device signed in to the same account addresses the same account/type folder.
 *
 * DIAGNOSTIC COPY ONLY: deploy as a separate Apps Script project and use a
 * dedicated empty Drive folder via CENTRAL_DIAGNOSTIC_ROOT_FOLDER_ID.
 * Never replace the production deployment or point this script at the
 * production backup root. Uploads here are isolated diagnostic copies.
 * SHA-256 and file-size checks validate file integrity, not account identity.
 */

const CONFIG = Object.freeze({
  maxUploadBytes: 15 * 1024 * 1024,   // 15 MiB (~20 MB base64) safe upload limit
  maxDownloadBytes: 20 * 1024 * 1024, // 20 MiB allows restoring legacy backups
  maxArchiveCount: 10,
  baseFileName: 'base_snapshot.saqia', // legacy compatibility
  baseFilePrefix: 'base_',
  archiveFolderName: 'archives',
  systemTypes: ['diesel', 'solar', 'equivalent_hybrid'],
  rateLimitWindowSeconds: 65,
  maxRequestsPerMinute: 30,
});

function doGet() {
  // Health check only; no backup data is read or written through GET.
  return jsonOutput_({
    status: 'success',
    service: 'saqia-central-backup-diagnostic',
    message: 'Central backup bridge is online.',
  });
}

function doPost(e) {
  let uidForLog = 'unknown';
  try {
    if (!e || !e.postData || !e.postData.contents) throw new Error('EMPTY_REQUEST');
    let request;
    try { request = JSON.parse(e.postData.contents); } catch (_) { throw new Error('INVALID_REQUEST'); }
    if (!request || typeof request !== 'object' || Array.isArray(request)) throw new Error('INVALID_REQUEST');
    const action = String(request.action || '').trim();
    if (!action) throw new Error('MISSING_ACTION');

    // UID comes from the Firebase account currently signed in on the app.
    // It is used only as the Drive account-folder namespace; no token lookup,
    // Identity Toolkit call, or station binding registry is performed here.
    const uid = validateUid_(request.uid);
    uidForLog = uid;
    enforceRateLimit_(uid);

    const props = PropertiesService.getScriptProperties();
    const rootFolderId = requiredProperty_(props, 'CENTRAL_DIAGNOSTIC_ROOT_FOLDER_ID');
    const systemType = validateSystemType_(request.systemType);

    if (action === 'upload') {
      const fileName = validateBackupFileName_(request.fileName || CONFIG.baseFileName);
      const expectedSha256 = validateRequiredSha256_(request.sha256);
      const bytes = decodeBackup_(request.fileBase64);
      const lock = LockService.getScriptLock();
      if (!lock.tryLock(25000)) throw new Error('BACKUP_BUSY');
      try {
        return handleUpload_(rootFolderId, uid, systemType, fileName, bytes, expectedSha256);
      } finally { lock.releaseLock(); }
    }
    if (action === 'download') {
      const fileName = validateBackupFileName_(request.fileName || CONFIG.baseFileName);
      return handleDownload_(rootFolderId, uid, systemType, fileName);
    }
    if (action === 'downloadLatestBase') return handleDownloadLatestBase_(rootFolderId, uid, systemType);
    if (action === 'downloadLatestArchive') return handleDownloadLatestArchive_(rootFolderId, uid, systemType);
    if (action === 'listArchives') return handleListArchives_(rootFolderId, uid, systemType);
    throw new Error('UNSUPPORTED_ACTION');
  } catch (error) {
    const code = safeErrorCode_(error);
    const requestId = Utilities.getUuid();
    const stage = error && error.backupStage ? String(error.backupStage) : 'request_validation_or_routing';
    const rawMsg = error && error.message ? String(error.message) : String(error);
    const stack = error && error.stack ? String(error.stack) : '';
    // This is an isolated diagnostic deployment: return sanitized exception details
    // so the client execution log can reveal failures when Web App logs are inaccessible.
    const diagnosticMessage = sanitizeDiagnosticDetail_(rawMsg, uidForLog, 600);
    const diagnosticStack = sanitizeDiagnosticDetail_(stack, uidForLog, 1400);
    console.error(JSON.stringify({
      event: 'central_backup_failure',
      requestId: requestId,
      code: code,
      stage: stage,
      uidSuffix: uidForLog === 'unknown' ? null : uidForLog.slice(-6),
      message: diagnosticMessage,
      stack: diagnosticStack
    }));
    const response = {
      status: 'error',
      code: code,
      message: publicErrorMessage_(code),
      requestId: requestId,
      stage: stage,
      diagnosticDetails: {
        errorName: error && error.name ? String(error.name) : 'Error',
        message: diagnosticMessage,
        stack: diagnosticStack
      }
    };
    if (code === 'STORED_FILE_CORRUPTED' && error && error.fileName) response.fileName = error.fileName;
    return jsonOutput_(response);
  }
}

function sanitizeDiagnosticDetail_(value, uid, maxLength) {
  let text = String(value || '');
  if (uid && uid !== 'unknown') {
    text = text.split(uid).join('[REDACTED_UID]');
  }
  // Remove common credential-like values and long opaque IDs from diagnostic output.
  text = text
    .replace(/Bearer\s+[^\s"'<>]+/gi, 'Bearer [REDACTED]')
    .replace(/AIza[0-9A-Za-z_-]{20,}/g, '[REDACTED_KEY]')
    .replace(/[A-Za-z0-9_-]{40,}/g, '[REDACTED_TOKEN_OR_ID]')
    .replace(/https?:\/\/[^\s"'<>]+/g, '[REDACTED_URL]');
  return text.slice(0, maxLength);
}

/* -------------------- Account Namespace & Rate Limiting ---------------- */

function validateUid_(value) {
  const uid = String(value || '').trim();
  // Shape validation only. This does not authenticate or look up the account.
  if (!/^[A-Za-z0-9_-]{1,128}$/.test(uid)) throw new Error('INVALID_UID');
  return uid;
}

function enforceRateLimit_(uid) {
  const cache = CacheService.getScriptCache();
  const minuteBucket = Math.floor(Date.now() / 60000);
  const key = 'rl_' + uid + '_' + minuteBucket;
  const current = Number(cache.get(key) || '0');
  if (current >= CONFIG.maxRequestsPerMinute) {
    throw new Error('RATE_LIMIT_EXCEEDED');
  }
  cache.put(key, String(current + 1), CONFIG.rateLimitWindowSeconds);
}

/* ------------------------------ Validation ----------------------------- */

function validateSystemType_(value) {
  const type = String(value || '').trim();
  if (CONFIG.systemTypes.indexOf(type) === -1) {
    throw new Error('INVALID_SYSTEM_TYPE');
  }
  return type;
}

function isArchiveFileName_(name) { return /^archive_[\p{L}\p{N}][\p{L}\p{N}._-]{0,120}\.saqia$/u.test(name); }
function isNamedBaseFileName_(name) { return /^base_[\p{L}\p{N}][\p{L}\p{N}._-]{0,80}\.saqia$/u.test(name); }
function validateBackupFileName_(value) {
  const name = String(value || '').trim();
  if (name === CONFIG.baseFileName || isNamedBaseFileName_(name) || isArchiveFileName_(name)) return name;
  throw new Error('INVALID_FILE_NAME');
}
function stationSlugFromBaseFileName_(fileName) {
  if (fileName === CONFIG.baseFileName) return 'المحطة';
  if (!isNamedBaseFileName_(fileName)) throw new Error('INVALID_FILE_NAME');
  return fileName.slice(CONFIG.baseFilePrefix.length, -'.saqia'.length);
}
function createArchiveFileName_(baseFileName) {
  const stamp = Utilities.formatDate(new Date(), 'UTC', 'yyyyMMdd_HHmmss');
  return 'archive_' + stationSlugFromBaseFileName_(baseFileName) + '_' + stamp + '_' + Date.now() + '.saqia';
}

function validateRequiredSha256_(value) {
  if (value === undefined || value === null || String(value).trim() === '') {
    throw new Error('MISSING_CHECKSUM');
  }
  const hex = String(value).trim().toLowerCase();
  if (!/^[0-9a-f]{64}$/.test(hex)) {
    throw new Error('INVALID_CHECKSUM');
  }
  return hex;
}

function computeSha256Hex_(bytes) {
  const digest = Utilities.computeDigest(Utilities.DigestAlgorithm.SHA_256, bytes);
  return digest.map(function(b) {
    const unsigned = b < 0 ? b + 256 : b;
    return (unsigned < 16 ? '0' : '') + unsigned.toString(16);
  }).join('');
}

function extractStoredSha256_(file) {
  const desc = String(file.getDescription() || '');
  if (desc.indexOf('sha256:') !== 0) return null;
  const hex = desc.substring(7).trim().toLowerCase();
  return /^[0-9a-f]{64}$/.test(hex) ? hex : null;
}

function decodeBackup_(value) {
  if (typeof value !== 'string' || !value) throw new Error('EMPTY_BACKUP');

  // Reject oversized input before decoding or allocating the byte array.
  const maxBase64Length = Math.ceil(CONFIG.maxUploadBytes / 3) * 4;
  if (value.length > maxBase64Length) throw new Error('BACKUP_TOO_LARGE');

  // Validate Base64 in linear time. Avoid a nested/repeated regex here:
  // Apps Script's regex engine can overflow its call stack on multi-megabyte payloads.
  if (value.length % 4 !== 0 || /[^A-Za-z0-9+/=]/.test(value)) {
    throw new Error('INVALID_BASE64');
  }

  const firstPadding = value.indexOf('=');
  const padding = value.endsWith('==') ? 2 : (value.endsWith('=') ? 1 : 0);
  if ((padding === 0 && firstPadding !== -1) ||
      (padding > 0 && firstPadding !== value.length - padding)) {
    throw new Error('INVALID_BASE64');
  }
  const estimatedBytes = (value.length / 4) * 3 - padding;
  if (estimatedBytes <= 0) throw new Error('EMPTY_BACKUP');
  if (estimatedBytes > CONFIG.maxUploadBytes) throw new Error('BACKUP_TOO_LARGE');

  let bytes;
  try {
    bytes = Utilities.base64Decode(value);
  } catch (_) {
    throw new Error('INVALID_BASE64');
  }
  if (!bytes || bytes.length === 0) throw new Error('EMPTY_BACKUP');
  if (bytes.length > CONFIG.maxUploadBytes) throw new Error('BACKUP_TOO_LARGE');

  // Some decoders are permissive; round-tripping guarantees canonical input.
  if (Utilities.base64Encode(bytes) !== value) throw new Error('INVALID_BASE64');
  return bytes;
}

/* ------------------------------ Drive layout ---------------------------- */

function getRootFolder_(rootFolderId) {
  try {
    return DriveApp.getFolderById(rootFolderId);
  } catch (error) {
    throw new Error('ROOT_FOLDER_UNAVAILABLE');
  }
}

function getOrCreateFolder_(parent, name) {
  const matches = parent.getFoldersByName(name);
  return matches.hasNext() ? matches.next() : parent.createFolder(name);
}

function findFolder_(parent, name) {
  const matches = parent.getFoldersByName(name);
  return matches.hasNext() ? matches.next() : null;
}

const ACCOUNT_UID_DESCRIPTION_PREFIX = 'saqia-firebase-uid:';

function stationDisplayNameFromFileName_(fileName) {
  const slug = stationSlugFromBaseFileName_(fileName);
  return slug.replace(/_/g, ' ').trim() || 'المحطة';
}

function accountFolderDisplayName_(stationName, uid) {
  const displayName = String(stationName || 'المحطة').trim().slice(0, 80) || 'المحطة';
  return displayName + ' — uid_' + uid.slice(0, 8);
}

function findAccountFolderByUid_(root, uid) {
  const marker = ACCOUNT_UID_DESCRIPTION_PREFIX + uid;
  const folders = root.getFolders();
  while (folders.hasNext()) {
    const folder = folders.next();
    if (String(folder.getDescription() || '') === marker) return folder;
  }
  // Backward compatibility: locate account folders created by older releases.
  return findFolder_(root, 'uid_' + uid);
}

function getOrCreateAccountFolder_(root, uid, stationName) {
  let accountFolder = findAccountFolderByUid_(root, uid);
  if (!accountFolder) {
    accountFolder = root.createFolder(accountFolderDisplayName_(stationName, uid));
  } else if (stationName) {
    // Rename the existing UID folder in place; its contents and file IDs remain intact.
    accountFolder.setName(accountFolderDisplayName_(stationName, uid));
  }
  accountFolder.setDescription(ACCOUNT_UID_DESCRIPTION_PREFIX + uid);
  return accountFolder;
}

function getOrCreateStationTypeFolder_(rootFolderId, uid, systemType, stationName) {
  const root = getRootFolder_(rootFolderId);
  const userFolder = getOrCreateAccountFolder_(root, uid, stationName);
  return getOrCreateFolder_(userFolder, systemType);
}

function findStationTypeFolder_(rootFolderId, uid, systemType) {
  const root = getRootFolder_(rootFolderId);
  const userFolder = findAccountFolderByUid_(root, uid);
  if (!userFolder) return null;
  const direct = findFolder_(userFolder, systemType);
  if (direct) return direct;
  // Read existing uid/<station UUID>/<type> backups created by older releases.
  const stations = userFolder.getFolders();
  while (stations.hasNext()) {
    const legacyTypeFolder = findFolder_(stations.next(), systemType);
    if (legacyTypeFolder) return legacyTypeFolder;
  }
  return null;
}

/* -------------------------------- Upload -------------------------------- */

function createVerifiedDriveFile_(folder, fileName, bytes, expectedSha256) {
  let file = null;
  try {
    file = folder.createFile(
      Utilities.newBlob(bytes, 'application/octet-stream', fileName)
    );
    if (file.getSize() !== bytes.length) throw new Error('DRIVE_SIZE_MISMATCH');
    const storedBytes = file.getBlob().getBytes();
    if (storedBytes.length !== bytes.length ||
        computeSha256Hex_(storedBytes) !== expectedSha256) {
      throw new Error('DRIVE_CONTENT_MISMATCH');
    }
    file.setDescription('sha256:' + expectedSha256);
    return file;
  } catch (error) {
    if (file) {
      try { file.setTrashed(true); } catch (_) {}
    }
    throw error;
  }
}

function handleUpload_(
  rootId, uid, systemType, fileName, bytes, expectedSha256
) {
  let stage = 'verify_payload_checksum';
  try {
    const actualSha256 = computeSha256Hex_(bytes);
    if (actualSha256 !== expectedSha256) throw new Error('CHECKSUM_MISMATCH');

    stage = 'prepare_station_folders';
    const stationName = stationDisplayNameFromFileName_(fileName);
    const stationFolder = getOrCreateStationTypeFolder_(rootId, uid, systemType, stationName);
    const isArchive = isArchiveFileName_(fileName);
    const archiveFolder = getOrCreateFolder_(stationFolder, CONFIG.archiveFolderName);
    let baseFile = null;
    let archiveFile = null;

    if (isArchive) {
      stage = 'create_and_verify_archive';
      archiveFile = createVerifiedDriveFile_(archiveFolder, fileName, bytes, actualSha256);
      stage = 'archive_cleanup_and_retention';
      trashOlderSameNameFiles_(archiveFolder, fileName, archiveFile.getId());
      enforceArchiveRetention_(archiveFolder);
      baseFile = archiveFile;
    } else {
      stage = 'create_and_verify_archive';
      const archiveName = createArchiveFileName_(fileName);
      archiveFile = createVerifiedDriveFile_(archiveFolder, archiveName, bytes, actualSha256);

      stage = 'create_and_verify_base';
      baseFile = createVerifiedDriveFile_(stationFolder, fileName, bytes, actualSha256);

      stage = 'base_duplicate_cleanup';
      try {
        trashOlderSameNameFiles_(stationFolder, fileName, baseFile.getId());
      } catch (cleanupError) {
        console.error('Base duplicate cleanup warning [uidSuffix=' + uid.slice(-6) + ']: ' +
          (cleanupError && cleanupError.message ? cleanupError.message : cleanupError));
      }

      stage = 'archive_retention';
      enforceArchiveRetention_(archiveFolder);
    }

    stage = 'build_success_response';
    return jsonOutput_({
      status: 'success',
      fileId: baseFile.getId(),
      fileName: baseFile.getName(),
      sizeBytes: baseFile.getSize(),
      sha256: actualSha256,
      verified: true,
      systemType: systemType,
      updatedAt: baseFile.getLastUpdated().toISOString(),
      archived: isArchive,
      archiveFileId: archiveFile.getId(),
      archiveFileName: archiveFile.getName(),
      archiveCountLimit: CONFIG.maxArchiveCount,
    });
  } catch (error) {
    try { error.backupStage = stage; } catch (_) {}
    throw error;
  }
}

function trashOlderSameNameFiles_(folder, fileName, keepId) {
  const iterator = folder.getFilesByName(fileName);
  while (iterator.hasNext()) {
    const file = iterator.next();
    if (file.getId() !== keepId) file.setTrashed(true);
  }
}

function compareFilesNewestFirst_(a, b) {
  const timeDiff = b.getLastUpdated().getTime() - a.getLastUpdated().getTime();
  if (timeDiff !== 0) return timeDiff;
  const createdDiff = b.getDateCreated().getTime() - a.getDateCreated().getTime();
  if (createdDiff !== 0) return createdDiff;
  const aName = a.getName();
  const bName = b.getName();
  if (aName === bName) return 0;
  return aName < bName ? 1 : -1;
}

function enforceArchiveRetention_(folder) {
  const iterator = folder.getFiles();
  const files = [];
  while (iterator.hasNext()) {
    const f = iterator.next();
    if (isArchiveFileName_(f.getName())) {
      files.push(f);
    }
  }
  files.sort(compareFilesNewestFirst_);
  for (let i = CONFIG.maxArchiveCount; i < files.length; i++) {
    files[i].setTrashed(true);
  }
}

/* ------------------------------- Restore -------------------------------- */

function handleDownload_(rootId, uid, systemType, fileName) {
  const stationFolder = findStationTypeFolder_(
    rootId, uid, systemType
  );
  if (!stationFolder) {
    return jsonOutput_({
      status: 'not_found',
      systemType: systemType,
      fileName: fileName,
    });
  }
  const folder = fileName.indexOf('archive_') === 0 ?
    findFolder_(stationFolder, CONFIG.archiveFolderName) : stationFolder;
  if (!folder) {
    return jsonOutput_({
      status: 'not_found',
      systemType: systemType,
      fileName: fileName,
    });
  }
  const iterator = folder.getFilesByName(fileName);
  const files = [];
  while (iterator.hasNext()) files.push(iterator.next());
  files.sort(compareFilesNewestFirst_);
  const file = files.length > 0 ? files[0] : null;
  if (!file) {
    return jsonOutput_({
      status: 'not_found',
      systemType: systemType,
      fileName: fileName,
    });
  }
  return downloadResponse_(file, systemType);
}

function handleDownloadLatestBase_(rootId, uid, systemType) {
  const stationFolder = findStationTypeFolder_(rootId, uid, systemType);
  if (!stationFolder) return jsonOutput_({ status: 'not_found', systemType: systemType, fileName: null });
  const iterator = stationFolder.getFiles(); const files = [];
  while (iterator.hasNext()) { const f = iterator.next(); if (f.getName() === CONFIG.baseFileName || isNamedBaseFileName_(f.getName())) files.push(f); }
  files.sort(compareFilesNewestFirst_); const file = files.length ? files[0] : null;
  if (!file) return jsonOutput_({ status: 'not_found', systemType: systemType, fileName: null });
  return downloadResponse_(file, systemType);
}

function handleDownloadLatestArchive_(rootId, uid, systemType) {
  const stationFolder = findStationTypeFolder_(
    rootId, uid, systemType
  );
  const archiveFolder = stationFolder ?
    findFolder_(stationFolder, CONFIG.archiveFolderName) : null;
  if (!archiveFolder) {
    return jsonOutput_({
      status: 'not_found',
      systemType: systemType,
      fileName: null,
    });
  }
  const iterator = archiveFolder.getFiles();
  const files = [];
  while (iterator.hasNext()) {
    const f = iterator.next();
    if (isArchiveFileName_(f.getName())) files.push(f);
  }
  files.sort(compareFilesNewestFirst_);
  const file = files.length > 0 ? files[0] : null;
  if (!file) {
    return jsonOutput_({
      status: 'not_found',
      systemType: systemType,
      fileName: null,
    });
  }
  return downloadResponse_(file, systemType);
}

function handleListArchives_(rootId, uid, systemType) {
  const stationFolder = findStationTypeFolder_(
    rootId, uid, systemType
  );
  const archiveFolder = stationFolder ?
    findFolder_(stationFolder, CONFIG.archiveFolderName) : null;
  if (!archiveFolder) {
    return jsonOutput_({
      status: 'success',
      systemType: systemType,
      archives: [],
    });
  }
  const iterator = archiveFolder.getFiles();
  const files = [];
  while (iterator.hasNext()) {
    const f = iterator.next();
    if (isArchiveFileName_(f.getName())) files.push(f);
  }
  files.sort(compareFilesNewestFirst_);
  return jsonOutput_({
    status: 'success',
    systemType: systemType,
    archives: files.slice(0, CONFIG.maxArchiveCount).map(function(file) {
      const storedSha256 = extractStoredSha256_(file);
      return {
        fileId: file.getId(),
        fileName: file.getName(),
        sizeBytes: file.getSize(),
        sha256: storedSha256,
        verified: storedSha256 !== null,
        lastUpdated: file.getLastUpdated().toISOString(),
      };
    }),
  });
}

function downloadResponse_(file, systemType) {
  if (file.getSize() > CONFIG.maxDownloadBytes) {
    throw new Error('BACKUP_TOO_LARGE');
  }
  const rawBytes = file.getBlob().getBytes();
  const sha256 = computeSha256Hex_(rawBytes);
  const expected = extractStoredSha256_(file);
  if (expected && expected !== sha256) {
    const err = new Error('STORED_FILE_CORRUPTED');
    err.fileName = file.getName();
    throw err;
  }
  const base64 = Utilities.base64Encode(rawBytes);
  return jsonOutput_({
    status: 'success',
    fileId: file.getId(),
    fileName: file.getName(),
    fileBase64: base64,
    sizeBytes: file.getSize(),
    sha256: sha256,
    verified: expected !== null,
    systemType: systemType,
    lastUpdated: file.getLastUpdated().toISOString(),
  });
}

/* ------------------------------- Helpers -------------------------------- */

function jsonOutput_(payload) {
  return ContentService
    .createTextOutput(JSON.stringify(payload))
    .setMimeType(ContentService.MimeType.JSON);
}

function requiredProperty_(props, key) {
  const value = props.getProperty(key);
  if (!value || !value.trim()) throw new Error('MISSING_CONFIG_' + key);
  return value.trim();
}

function safeErrorCode_(error) {
  const code = error && error.message ? String(error.message) : '';
  const known = [
    'EMPTY_REQUEST', 'INVALID_REQUEST', 'MISSING_ACTION', 'UNSUPPORTED_ACTION',
    'INVALID_UID', 'INVALID_SYSTEM_TYPE', 'INVALID_FILE_NAME',
    'EMPTY_BACKUP', 'INVALID_BASE64',
    'BACKUP_TOO_LARGE', 'BACKUP_BUSY', 'DRIVE_SIZE_MISMATCH', 'DRIVE_CONTENT_MISMATCH',
    'MISSING_CHECKSUM', 'INVALID_CHECKSUM', 'CHECKSUM_MISMATCH', 'STORED_FILE_CORRUPTED',
    'RATE_LIMIT_EXCEEDED', 'ROOT_FOLDER_UNAVAILABLE',
    'MISSING_CONFIG_CENTRAL_DIAGNOSTIC_ROOT_FOLDER_ID',
  ];
  return known.indexOf(code) >= 0 ? code : 'INTERNAL_ERROR';
}

function publicErrorMessage_(code) {
  const messages = {
    EMPTY_REQUEST: 'Request body is missing',
    INVALID_REQUEST: 'Invalid request body',
    MISSING_ACTION: 'Request action is required',
    UNSUPPORTED_ACTION: 'Unsupported action',
    INVALID_UID: 'Invalid account UID',
    INVALID_SYSTEM_TYPE: 'Unsupported system type',
    INVALID_FILE_NAME: 'Invalid backup file name',
    EMPTY_BACKUP: 'Backup payload is empty',
    INVALID_BASE64: 'Backup payload is not valid base64',
    BACKUP_TOO_LARGE: 'Backup exceeds the allowed file size limit',
    BACKUP_BUSY: 'Another central backup operation is in progress',
    DRIVE_SIZE_MISMATCH: 'Drive did not store the complete backup',
    DRIVE_CONTENT_MISMATCH: 'Drive did not store the exact verified backup content',
    MISSING_CHECKSUM: 'SHA-256 checksum is required for every upload',
    INVALID_CHECKSUM: 'Invalid SHA-256 checksum format',
    CHECKSUM_MISMATCH: 'Uploaded backup checksum does not match payload',
    STORED_FILE_CORRUPTED: 'Stored backup checksum verification failed',
    RATE_LIMIT_EXCEEDED: 'Too many requests; retry shortly',
    ROOT_FOLDER_UNAVAILABLE: 'Central backup Drive root folder is unavailable',
    INTERNAL_ERROR: 'Central backup service error',
  };
  return messages[code] || messages.INTERNAL_ERROR;
}
