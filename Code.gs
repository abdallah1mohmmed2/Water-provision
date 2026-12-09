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
 * First-time station claims require a valid, enabled Firebase Authentication
 * account. Purchaser accounts are provisioned by the station administrator
 * in Firebase Console; no parallel UID allowlist is maintained in Script Properties.
 *
 * Source of truth: this file is mirrored byte-for-byte at apps_script/Code.gs.
 *
 * Operational Notes:
 *   - Station bindings are cached for 60 seconds (bindingCacheTtlSeconds).
 *     Manual edits or deletions in the sheet take up to 60s to propagate
 *     unless invalidateStationBindingCache(uid) is run manually.
 *   - Negative lookups (STATION_BINDING_NOT_FOUND) are cached briefly (20s)
 *     to protect against repeated queries by unregistered accounts.
 *   - Rate limiting uses a fixed minute bucket in CacheService (best-effort,
 *     no lock, burst possible across minute boundaries) after token check.
 *   - `verified` meaning:
 *       * On upload: true only when client supplied `sha256` and it matched.
 *       * On download / listArchives: true when Drive file description holds a
 *         valid stored `sha256` (and matched downloaded bytes on download).
 *   - If download returns STORED_FILE_CORRUPTED for base_snapshot.saqia, the
 *     client should fall back to listArchives / downloadLatestArchive.
 *
 * Sheet: StationBindings; columns A-C: stationUuid, uid, systemType.
 */

const CONFIG = Object.freeze({
  maxUploadBytes: 15 * 1024 * 1024,   // 15 MiB (~20 MB base64) safe upload limit
  maxDownloadBytes: 20 * 1024 * 1024, // 20 MiB allows restoring legacy backups
  maxArchiveCount: 10,
  baseFileName: 'base_snapshot.saqia',
  archiveFolderName: 'archives',
  bindingsSheetName: 'StationBindings',
  systemTypes: ['diesel', 'solar', 'equivalent_hybrid'],
  bindingCacheTtlSeconds: 60,
  negativeBindingCacheTtlSeconds: 20,
  rateLimitWindowSeconds: 65,
  maxRequestsPerMinute: 30,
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
  let uidForLog = 'unknown';
  let tokenForDiagnostics = '';
  try {
    if (!e || !e.postData || !e.postData.contents) {
      throw new Error('EMPTY_REQUEST');
    }
    let request;
    try {
      request = JSON.parse(e.postData.contents);
    } catch (_) {
      throw new Error('INVALID_REQUEST');
    }
    if (!request || typeof request !== 'object' || Array.isArray(request)) {
      throw new Error('INVALID_REQUEST');
    }

    const action = String(request.action || '').trim();
    if (!action) throw new Error('MISSING_ACTION');

    const idToken = String(request.idToken || '').trim();
    if (!idToken || idToken.length > 10000) throw new Error('MISSING_ID_TOKEN');
    tokenForDiagnostics = idToken;

    const props = PropertiesService.getScriptProperties();
    const apiKey = requiredProperty_(props, 'FIREBASE_WEB_API_KEY');

    // Verify token before reading client station fields or registry config.
    const user = verifyFirebaseIdToken_(idToken, apiKey);
    uidForLog = user.uid;

    enforceRateLimit_(user.uid);

    const bindingsSpreadsheetId = requiredProperty_(
      props, 'CENTRAL_BINDINGS_SPREADSHEET_ID'
    );

    // Clean replacement device lookup before DB initialization.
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
    const rootFolderId = requiredProperty_(props, 'CENTRAL_ROOT_FOLDER_ID');

    if (action === 'upload') {
      const fileName = validateBackupFileName_(
        request.fileName || CONFIG.baseFileName
      );
      const expectedSha256 = validateRequiredSha256_(request.sha256);
      const bytes = decodeBackup_(request.fileBase64);

      // Single script lock covers both station binding claim and Drive file replacement.
      const lock = LockService.getScriptLock();
      if (!lock.tryLock(25000)) throw new Error('BACKUP_BUSY');
      try {
        const binding = findOrCreateStationBindingLocked_(
          bindingsSpreadsheetId, stationUuid, systemType, user.uid
        );
        if (binding.stationUuid !== stationUuid ||
            binding.systemType !== systemType) {
          throw new Error('STATION_NOT_AUTHORIZED');
        }
        return handleUpload_(
          rootFolderId, user.uid, stationUuid, systemType, fileName, bytes, expectedSha256
        );
      } finally {
        lock.releaseLock();
      }
    }

    // Read operations verify existing binding (cached) and never create folders/rows.
    const binding = lookupStationBindingByUid_(bindingsSpreadsheetId, user.uid);
    if (binding.stationUuid !== stationUuid ||
        binding.systemType !== systemType) {
      throw new Error('STATION_NOT_AUTHORIZED');
    }

    if (action === 'download') {
      const fileName = validateBackupFileName_(
        request.fileName || CONFIG.baseFileName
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
    if (code === 'INTERNAL_ERROR') {
      const rawMsg = error && error.message ? String(error.message) : String(error);
      console.error('Central backup INTERNAL_ERROR [uid=' + uidForLog + ']: ' + rawMsg);
    } else {
      console.error('Central backup rejected [uid=' + uidForLog + ']: ' + code);
    }
    const response = {
      status: 'error',
      code: code,
      message: publicErrorMessage_(code),
    };
    // Safe upstream diagnostics only: never return or log the ID token or API key.
    if (error && error.firebaseHttpStatus !== undefined) {
      response.firebaseHttpStatus = error.firebaseHttpStatus;
    }
    if (error && error.firebaseErrorCode) {
      response.firebaseErrorCode = error.firebaseErrorCode;
    }
    if (code === 'FIREBASE_TOKEN_REJECTED' && tokenForDiagnostics) {
      response.tokenDiagnostics = inspectFirebaseTokenShape_(tokenForDiagnostics);
    }
    if (code === 'STORED_FILE_CORRUPTED' && error && error.fileName) {
      response.fileName = error.fileName;
    }
    return jsonOutput_(response);
  }
}

/* -------------------- Authentication & Rate Limiting ------------------ */

/**
 * Diagnostic only: decode untrusted JWT claims to inspect token shape/project.
 * This NEVER authenticates the token. Firebase accounts:lookup remains the
 * sole verification step. Never return/log token body, signature, UID or email.
 */
function inspectFirebaseTokenShape_(token) {
  const parts = String(token || '').split('.');
  const result = {
    tokenLength: String(token || '').length,
    jwtPartCount: parts.length,
    payloadDecoded: false,
    audienceMatchesExpectedProject: false,
    issuerMatchesExpectedProject: false,
    expired: null,
  };
  if (parts.length !== 3 || !parts[1]) return result;
  try {
    const bytes = Utilities.base64DecodeWebSafe(parts[1]);
    const payload = JSON.parse(Utilities.newBlob(bytes).getDataAsString('UTF-8'));
    result.payloadDecoded = true;
    const expectedProject = 'manzoma-ststion';
    const aud = typeof payload.aud === 'string' ? payload.aud : '';
    const iss = typeof payload.iss === 'string' ? payload.iss : '';
    result.audience = aud.slice(0, 120);
    result.issuer = iss.slice(0, 160);
    result.audienceMatchesExpectedProject = aud === expectedProject;
    result.issuerMatchesExpectedProject = iss ===
      'https://securetoken.google.com/' + expectedProject;
    if (typeof payload.exp === 'number') {
      result.expired = payload.exp <= Math.floor(Date.now() / 1000);
      result.expiresAtUnix = payload.exp;
    }
  } catch (_) {
    // Keep only shape indicators; malformed token data is never echoed.
  }
  return result;
}

function firebaseUpstreamErrorCode_(payload) {
  const error = payload && payload.error ? payload.error : {};
  const candidates = [];
  if (error.message) candidates.push(error.message);
  if (error.status) candidates.push(error.status);
  if (Array.isArray(error.errors)) {
    error.errors.forEach(function(item) {
      if (item && item.reason) candidates.push(item.reason);
      if (item && item.message) candidates.push(item.message);
    });
  }
  if (Array.isArray(error.details)) {
    error.details.forEach(function(item) {
      if (item && item.reason) candidates.push(item.reason);
      if (item && item.message) candidates.push(item.message);
      if (item && item['@type']) candidates.push(item['@type']);
    });
  }
  for (let i = 0; i < candidates.length; i++) {
    const value = String(candidates[i] || '').trim();
    const symbolic = value.split(':')[0].trim().toUpperCase();
    if (/^[A-Z][A-Z0-9_]{1,79}$/.test(symbolic)) return symbolic;
  }
  // Convert common human-readable Google API errors into safe stable labels.
  const text = candidates.join(' ').toLowerCase();
  if (/api.?key|key.{0,30}(invalid|blocked|restrict)/.test(text)) {
    return 'API_KEY_REJECTED_OR_RESTRICTED';
  }
  if (/quota|too many requests|rate.?limit/.test(text)) return 'QUOTA_EXCEEDED';
  if (/id.?token|token.{0,30}(invalid|expired|reject)/.test(text)) {
    return 'INVALID_ID_TOKEN';
  }
  return 'UNRECOGNIZED_FIREBASE_ERROR';
}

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

  const httpStatus = response.getResponseCode();
  let payload = {};
  try {
    payload = JSON.parse(response.getContentText() || '{}');
  } catch (_) {
    const malformed = new Error('FIREBASE_AUTH_LOOKUP_FAILED');
    malformed.firebaseHttpStatus = httpStatus;
    malformed.firebaseErrorCode = 'MALFORMED_FIREBASE_RESPONSE';
    throw malformed;
  }

  if (httpStatus !== 200) {
    const upstreamCode = firebaseUpstreamErrorCode_(payload);

    // Separate API-key/project configuration failures from rejected user tokens.
    const apiKeyErrors = [
      'API_KEY_INVALID',
      'API_KEY_SERVICE_BLOCKED',
      'PROJECT_NOT_FOUND',
      'API_KEY_EXPIRED',
      'API_KEY_REJECTED_OR_RESTRICTED',
    ];
    const tokenErrors = [
      'INVALID_ID_TOKEN',
      'TOKEN_EXPIRED',
      'USER_NOT_FOUND',
      'INVALID_ARGUMENT',
    ];
    const rateLimitErrors = [
      'TOO_MANY_ATTEMPTS_TRY_LATER',
      'QUOTA_EXCEEDED',
    ];

    let code = 'FIREBASE_AUTH_LOOKUP_FAILED';
    if (apiKeyErrors.indexOf(upstreamCode) >= 0) {
      code = 'FIREBASE_API_KEY_REJECTED';
    } else if (tokenErrors.indexOf(upstreamCode) >= 0) {
      // Keep this stable: the Flutter client refreshes the ID token once for this code.
      code = 'FIREBASE_TOKEN_REJECTED';
    } else if (rateLimitErrors.indexOf(upstreamCode) >= 0) {
      code = 'FIREBASE_AUTH_RATE_LIMITED';
    } else if (upstreamCode === 'USER_DISABLED') {
      code = 'FIREBASE_USER_INVALID';
    }

    const authError = new Error(code);
    authError.firebaseHttpStatus = httpStatus;
    // Firebase's symbolic error code is safe to expose; never include its raw body.
    authError.firebaseErrorCode = /^[A-Z0-9_]{1,80}$/.test(upstreamCode)
      ? upstreamCode
      : 'UNKNOWN';
    throw authError;
  }

  if (!payload.users || payload.users.length !== 1 ||
      !payload.users[0].localId || payload.users[0].disabled === true) {
    throw new Error('FIREBASE_USER_INVALID');
  }
  return { uid: String(payload.users[0].localId).trim() };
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

/* ------------------------- Station Registry --------------------------- */

const NEGATIVE_BINDING_MARKER = '__NOT_FOUND__';

function sanitizeCellText_(value) {
  // Strip invisible directional marks (e.g., U+200E, U+200F, BOM) and whitespace.
  return String(value || '')
    .replace(/[\u200B-\u200F\uFEFF]/g, '')
    .trim();
}

function bindingCacheKey_(uid) {
  return 'bind_' + uid;
}

/**
 * Administrative helper: run manually from the Apps Script editor after
 * revoking or editing a user's row in StationBindings to clear cache immediately.
 */
function invalidateStationBindingCache(uid) {
  const cleanUid = String(uid || '').trim();
  if (!cleanUid) return;
  CacheService.getScriptCache().remove(bindingCacheKey_(cleanUid));
}

/**
 * Administrative helper: formats columns A:C as plain text on an already-verified
 * StationBindings sheet without touching data during normal client requests.
 */
function formatStationBindingsColumnsAsText() {
  const props = PropertiesService.getScriptProperties();
  const spreadsheetId = requiredProperty_(props, 'CENTRAL_BINDINGS_SPREADSHEET_ID');
  const spreadsheet = SpreadsheetApp.openById(spreadsheetId);
  const sheet = spreadsheet.getSheetByName(CONFIG.bindingsSheetName);
  if (!sheet) throw new Error('STATION_REGISTRY_UNAVAILABLE');
  assertValidHeaders_(sheet);
  sheet.getRange('A:C').setNumberFormat('@');
}

function assertValidHeaders_(sheet) {
  const headers = sheet.getRange(1, 1, 1, 3).getDisplayValues()[0]
    .map(sanitizeCellText_);
  if (headers[0] !== 'stationUuid' || headers[1] !== 'uid' ||
      headers[2] !== 'systemType') {
    throw new Error('STATION_REGISTRY_INVALID_HEADERS');
  }
}

function lookupStationBindingByUid_(spreadsheetId, uid) {
  const cache = CacheService.getScriptCache();
  const cached = cache.get(bindingCacheKey_(uid));
  if (cached === NEGATIVE_BINDING_MARKER) {
    throw new Error('STATION_BINDING_NOT_FOUND');
  }
  if (cached) {
    try {
      const parsed = JSON.parse(cached);
      if (parsed && parsed.stationUuid && parsed.systemType) {
        return parsed;
      }
    } catch (_) {
      cache.remove(bindingCacheKey_(uid));
    }
  }

  let spreadsheet;
  try {
    spreadsheet = SpreadsheetApp.openById(spreadsheetId);
  } catch (error) {
    throw new Error('STATION_REGISTRY_UNAVAILABLE');
  }
  const sheet = spreadsheet.getSheetByName(CONFIG.bindingsSheetName);
  if (!sheet) throw new Error('STATION_REGISTRY_UNAVAILABLE');
  if (sheet.getLastRow() < 2) {
    cache.put(
      bindingCacheKey_(uid),
      NEGATIVE_BINDING_MARKER,
      CONFIG.negativeBindingCacheTtlSeconds
    );
    throw new Error('STATION_BINDING_NOT_FOUND');
  }
  assertValidHeaders_(sheet);

  const rows = sheet.getRange(2, 1, sheet.getLastRow() - 1, 3).getDisplayValues();
  let match = null;
  for (let i = 0; i < rows.length; i++) {
    const rowUid = sanitizeCellText_(rows[i][1]);
    if (rowUid !== uid) continue;
    if (match !== null) throw new Error('STATION_REGISTRY_DUPLICATE');
    try {
      match = {
        stationUuid: validateUuid_(sanitizeCellText_(rows[i][0])),
        systemType: validateSystemType_(sanitizeCellText_(rows[i][2])),
      };
    } catch (_) {
      throw new Error('STATION_REGISTRY_INVALID_ROW');
    }
  }
  if (match === null) {
    cache.put(
      bindingCacheKey_(uid),
      NEGATIVE_BINDING_MARKER,
      CONFIG.negativeBindingCacheTtlSeconds
    );
    throw new Error('STATION_BINDING_NOT_FOUND');
  }

  cache.put(
    bindingCacheKey_(uid),
    JSON.stringify(match),
    CONFIG.bindingCacheTtlSeconds
  );
  return match;
}

function findOrCreateStationBindingLocked_(
  spreadsheetId, stationUuid, systemType, uid
) {
  let spreadsheet;
  try {
    spreadsheet = SpreadsheetApp.openById(spreadsheetId);
  } catch (error) {
    throw new Error('STATION_REGISTRY_UNAVAILABLE');
  }
  const sheet = spreadsheet.getSheetByName(CONFIG.bindingsSheetName);
  if (!sheet) throw new Error('STATION_REGISTRY_UNAVAILABLE');

  if (sheet.getLastRow() === 0) {
    const headerRange = sheet.getRange(1, 1, 1, 3);
    headerRange.setNumberFormat('@');
    headerRange.setValues([['stationUuid', 'uid', 'systemType']]);
  }
  assertValidHeaders_(sheet);

  const lastRow = sheet.getLastRow();
  const rows = lastRow >= 2 ?
    sheet.getRange(2, 1, lastRow - 1, 3).getDisplayValues() : [];
  let stationRow = -1;
  let uidRow = -1;

  for (let i = 0; i < rows.length; i++) {
    const rowUuid = sanitizeCellText_(rows[i][0]).toLowerCase();
    const rowUid = sanitizeCellText_(rows[i][1]);
    if (rowUuid === stationUuid) {
      if (stationRow !== -1) throw new Error('STATION_REGISTRY_DUPLICATE');
      stationRow = i;
    }
    if (rowUid === uid) {
      if (uidRow !== -1) throw new Error('STATION_REGISTRY_DUPLICATE');
      uidRow = i;
    }
  }

  if (stationRow !== -1) {
    const row = rows[stationRow];
    if (sanitizeCellText_(row[1]) !== uid ||
        sanitizeCellText_(row[2]) !== systemType) {
      throw new Error('STATION_NOT_AUTHORIZED');
    }
    if (uidRow !== stationRow) throw new Error('STATION_REGISTRY_DUPLICATE');
    const verified = { stationUuid: stationUuid, systemType: systemType };
    CacheService.getScriptCache().put(
      bindingCacheKey_(uid),
      JSON.stringify(verified),
      CONFIG.bindingCacheTtlSeconds
    );
    return verified;
  }

  // One Firebase account may claim only one station.
  if (uidRow !== -1) throw new Error('STATION_NOT_AUTHORIZED');

  // This function is called only after verifyFirebaseIdToken_ has confirmed
  // that the caller's Firebase ID token belongs to an existing, enabled user.
  // Firebase Auth is the purchaser-account source of truth; no UID allowlist
  // is duplicated in Apps Script. Existing and new claims share the same
  // one-UID/one-station checks above.

  const newRowIndex = lastRow + 1;
  const newRange = sheet.getRange(newRowIndex, 1, 1, 3);
  newRange.setNumberFormat('@');
  newRange.setValues([[stationUuid, uid, systemType]]);
  SpreadsheetApp.flush();

  const created = { stationUuid: stationUuid, systemType: systemType };
  CacheService.getScriptCache().put(
    bindingCacheKey_(uid),
    JSON.stringify(created),
    CONFIG.bindingCacheTtlSeconds
  );
  return created;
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

function isArchiveFileName_(name) {
  return /^archive_[A-Za-z0-9][A-Za-z0-9._-]{0,100}\.saqia$/.test(name);
}

function validateBackupFileName_(value) {
  const name = String(value || '').trim();
  if (name === CONFIG.baseFileName) return name;
  if (isArchiveFileName_(name)) return name;
  throw new Error('INVALID_FILE_NAME');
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

  // Accept canonical RFC 4648 Base64 only: no whitespace, URL-safe alphabet,
  // misplaced padding, omitted padding, or trailing garbage.
  if (value.length % 4 !== 0 ||
      !/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(value)) {
    throw new Error('INVALID_BASE64');
  }

  const padding = value.endsWith('==') ? 2 : (value.endsWith('=') ? 1 : 0);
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

function getOrCreateStationTypeFolder_(rootFolderId, uid, stationUuid, systemType) {
  const root = getRootFolder_(rootFolderId);
  const userFolder = getOrCreateFolder_(root, 'uid_' + uid);
  const stationFolder = getOrCreateFolder_(userFolder, stationUuid);
  return getOrCreateFolder_(stationFolder, systemType);
}

function findStationTypeFolder_(rootFolderId, uid, stationUuid, systemType) {
  const root = getRootFolder_(rootFolderId);
  const userFolder = findFolder_(root, 'uid_' + uid);
  if (!userFolder) return null;
  const stationFolder = findFolder_(userFolder, stationUuid);
  if (!stationFolder) return null;
  return findFolder_(stationFolder, systemType);
}

/* -------------------------------- Upload -------------------------------- */

function handleUpload_(
  rootId, uid, stationUuid, systemType, fileName, bytes, expectedSha256
) {
  const actualSha256 = computeSha256Hex_(bytes);
  if (actualSha256 !== expectedSha256) {
    throw new Error('CHECKSUM_MISMATCH');
  }

  const stationFolder = getOrCreateStationTypeFolder_(
    rootId, uid, stationUuid, systemType
  );
  const isArchive = fileName.indexOf('archive_') === 0;
  const targetFolder = isArchive ?
    getOrCreateFolder_(stationFolder, CONFIG.archiveFolderName) : stationFolder;

  const blob = Utilities.newBlob(
    bytes, 'application/octet-stream', fileName
  );
  let newFile = null;
  try {
    newFile = targetFolder.createFile(blob);
    if (newFile.getSize() !== bytes.length) {
      throw new Error('DRIVE_SIZE_MISMATCH');
    }
    newFile.setDescription('sha256:' + actualSha256);
  } catch (err) {
    if (newFile) {
      try { newFile.setTrashed(true); } catch (_) {}
    }
    throw err;
  }

  // Post-save cleanup steps are isolated so a failure in one does not skip
  // the other or falsely report a failed upload after the file is saved.
  try {
    trashOlderSameNameFiles_(targetFolder, fileName, newFile.getId());
  } catch (cleanupErr) {
    console.error(
      'Post-upload duplicate cleanup warning [uid=' + uid + ', file=' + fileName + ']: ' +
      (cleanupErr && cleanupErr.message ? cleanupErr.message : cleanupErr)
    );
  }

  if (isArchive) {
    try {
      enforceArchiveRetention_(targetFolder);
    } catch (retentionErr) {
      console.error(
        'Post-upload archive retention warning [uid=' + uid + ', file=' + fileName + ']: ' +
        (retentionErr && retentionErr.message ? retentionErr.message : retentionErr)
      );
    }
  }

  return jsonOutput_({
    status: 'success',
    fileId: newFile.getId(),
    fileName: newFile.getName(),
    sizeBytes: newFile.getSize(),
    sha256: actualSha256,
    verified: true,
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

function handleDownload_(rootId, uid, stationUuid, systemType, fileName) {
  const stationFolder = findStationTypeFolder_(
    rootId, uid, stationUuid, systemType
  );
  if (!stationFolder) {
    return jsonOutput_({
      status: 'not_found',
      stationUuid: stationUuid,
      systemType: systemType,
      fileName: fileName,
    });
  }
  const folder = fileName.indexOf('archive_') === 0 ?
    findFolder_(stationFolder, CONFIG.archiveFolderName) : stationFolder;
  if (!folder) {
    return jsonOutput_({
      status: 'not_found',
      stationUuid: stationUuid,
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
      stationUuid: stationUuid,
      systemType: systemType,
      fileName: fileName,
    });
  }
  return downloadResponse_(file, stationUuid, systemType);
}

function handleDownloadLatestArchive_(rootId, uid, stationUuid, systemType) {
  const stationFolder = findStationTypeFolder_(
    rootId, uid, stationUuid, systemType
  );
  const archiveFolder = stationFolder ?
    findFolder_(stationFolder, CONFIG.archiveFolderName) : null;
  if (!archiveFolder) {
    return jsonOutput_({
      status: 'not_found',
      stationUuid: stationUuid,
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
      stationUuid: stationUuid,
      systemType: systemType,
      fileName: null,
    });
  }
  return downloadResponse_(file, stationUuid, systemType);
}

function handleListArchives_(rootId, uid, stationUuid, systemType) {
  const stationFolder = findStationTypeFolder_(
    rootId, uid, stationUuid, systemType
  );
  const archiveFolder = stationFolder ?
    findFolder_(stationFolder, CONFIG.archiveFolderName) : null;
  if (!archiveFolder) {
    return jsonOutput_({
      status: 'success',
      stationUuid: stationUuid,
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
    stationUuid: stationUuid,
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

function downloadResponse_(file, stationUuid, systemType) {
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
    stationUuid: stationUuid,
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
    'INVALID_STATION_ID', 'INVALID_SYSTEM_TYPE', 'INVALID_FILE_NAME',
    'MISSING_ID_TOKEN', 'EMPTY_BACKUP', 'INVALID_BASE64',
    'BACKUP_TOO_LARGE', 'BACKUP_BUSY', 'DRIVE_SIZE_MISMATCH',
    'MISSING_CHECKSUM', 'INVALID_CHECKSUM', 'CHECKSUM_MISMATCH', 'STORED_FILE_CORRUPTED',
    'RATE_LIMIT_EXCEEDED', 'ROOT_FOLDER_UNAVAILABLE',
    'FIREBASE_TOKEN_REJECTED', 'FIREBASE_API_KEY_REJECTED',
    'FIREBASE_AUTH_RATE_LIMITED', 'FIREBASE_AUTH_LOOKUP_FAILED',
    'FIREBASE_USER_INVALID',
    'STATION_NOT_AUTHORIZED', 'STATION_REGISTRY_UNAVAILABLE',
    'STATION_REGISTRY_INVALID_HEADERS',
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
    MISSING_ACTION: 'Request action is required',
    UNSUPPORTED_ACTION: 'Unsupported action',
    INVALID_STATION_ID: 'Invalid station UUID',
    INVALID_SYSTEM_TYPE: 'Unsupported system type',
    INVALID_FILE_NAME: 'Invalid backup file name',
    MISSING_ID_TOKEN: 'Unauthorized: Firebase token is required',
    EMPTY_BACKUP: 'Backup payload is empty',
    INVALID_BASE64: 'Backup payload is not valid base64',
    BACKUP_TOO_LARGE: 'Backup exceeds the allowed file size limit',
    BACKUP_BUSY: 'Another central backup operation is in progress',
    DRIVE_SIZE_MISMATCH: 'Drive did not store the complete backup',
    MISSING_CHECKSUM: 'SHA-256 checksum is required for every upload',
    INVALID_CHECKSUM: 'Invalid SHA-256 checksum format',
    CHECKSUM_MISMATCH: 'Uploaded backup checksum does not match payload',
    STORED_FILE_CORRUPTED: 'Stored backup checksum verification failed',
    RATE_LIMIT_EXCEEDED: 'Too many requests; retry shortly',
    ROOT_FOLDER_UNAVAILABLE: 'Central backup Drive root folder is unavailable',
    FIREBASE_TOKEN_REJECTED: 'Firebase ID token was rejected; the app may refresh and retry once',
    FIREBASE_API_KEY_REJECTED: 'Firebase API key or its project/API restrictions were rejected by Identity Toolkit',
    FIREBASE_AUTH_RATE_LIMITED: 'Firebase Authentication temporarily rate-limited the verification request',
    FIREBASE_AUTH_LOOKUP_FAILED: 'Firebase token verification failed for another upstream reason; inspect the diagnostic code',
    FIREBASE_USER_INVALID: 'Firebase user is unavailable or disabled',
    STATION_NOT_AUTHORIZED: 'Firebase user is not authorized for this station and system type',
    STATION_BINDING_NOT_FOUND: 'No station is registered for this Firebase account yet',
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
