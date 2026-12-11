'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');

const rootPath = path.resolve(__dirname, '../../Code.gs');
const mirrorPath = path.resolve(__dirname, '../Code.gs');
const source = fs.readFileSync(rootPath, 'utf8');

function makeContext({ rows = [], properties = {} } = {}) {
  const writes = [];
  const headers = ['stationUuid', 'uid', 'systemType'];
  const sheet = {
    getLastRow() { return rows.length + 1; },
    getRange(row, column, rowCount, columnCount) {
      if (row === 1) return { getDisplayValues() { return [headers]; } };
      if (row === 2 && rowCount > 0 && rows.length) {
        return { getDisplayValues() { return rows; } };
      }
      return {
        setNumberFormat() {},
        setValues(values) { writes.push(...values); rows.push(...values); },
      };
    },
  };

  const context = vm.createContext({
    console,
    Utilities: {
      base64Decode(value) { return Array.from(Buffer.from(value, 'base64')); },
      base64Encode(bytes) { return Buffer.from(bytes).toString('base64'); },
      formatDate() { return '20261210_120000'; },
    },
    CacheService: {
      getScriptCache() {
        return { put() {}, remove() {}, get() { return null; } };
      },
    },
    SpreadsheetApp: {
      openById() { return { getSheetByName() { return sheet; } }; },
      flush() {},
    },
  });
  vm.runInContext(source, context, { filename: 'Code.gs' });
  return { context, writes, sheet };
}

function run(context, expression) {
  return vm.runInContext(expression, context);
}

test('root Code.gs and apps_script mirror stay identical', () => {
  assert.equal(fs.readFileSync(mirrorPath, 'utf8'), source);
});

test('SHA-256 is mandatory and accepts exactly 64 hexadecimal characters', () => {
  const { context } = makeContext();
  const digest = 'a'.repeat(64);
  assert.equal(run(context, "validateRequiredSha256_('" + digest + "')"), digest);
  assert.throws(() => run(context, 'validateRequiredSha256_(undefined)'), /MISSING_CHECKSUM/);
  assert.throws(() => run(context, "validateRequiredSha256_('')"), /MISSING_CHECKSUM/);
  assert.throws(() => run(context, "validateRequiredSha256_('xyz')"), /INVALID_CHECKSUM/);
});

test('Base64 decoder accepts canonical payloads and rejects malformed variants', () => {
  const { context } = makeContext();
  const bytes = run(context, "decodeBackup_('aGVsbG8=')");
  assert.equal(Buffer.from(bytes).toString('utf8'), 'hello');

  for (const invalid of [
    'aGVsbG8',
    'aGVs bG8=',
    'aGVsbG8===',
    'aGVsbG8_',
    'aGVsbG8=garbage',
    'Zh==',
  ]) {
    assert.throws(
      () => run(context, 'decodeBackup_(' + JSON.stringify(invalid) + ')'),
      /INVALID_BASE64/,
      'Expected ' + JSON.stringify(invalid) + ' to be rejected',
    );
  }
});

test('oversized Base64 is rejected before decoding', () => {
  const { context } = makeContext();
  const oversized = 'A'.repeat(20 * 1024 * 1024 + 8);
  assert.throws(
    () => run(context, 'decodeBackup_(' + JSON.stringify(oversized) + ')'),
    /BACKUP_TOO_LARGE/,
  );
});

test('central bridge uses the supplied account UID without Firebase token or sheet verification', () => {
  const { context } = makeContext();
  assert.equal(run(context, "validateUid_('firebase-user-uid_123')"), 'firebase-user-uid_123');
  assert.throws(() => run(context, "validateUid_('')"), /INVALID_UID/);
  assert.throws(() => run(context, "validateUid_('../other-account')"), /INVALID_UID/);
  assert.equal(source.includes('verifyFirebaseIdToken_'), false);
  assert.equal(source.includes('FIREBASE_WEB_API_KEY'), false);
  assert.equal(source.includes('CENTRAL_BINDINGS_SPREADSHEET_ID'), false);
  assert.match(source, /validateUid_\(request\.uid\)/);
  assert.match(source, /uid_['"]? \+ uid/);
});

test('central backup filenames preserve Arabic station names', () => {
  const { context } = makeContext();
  assert.equal(run(context, "validateBackupFileName_('base_محطة_النور.saqia')"), 'base_محطة_النور.saqia');
  assert.equal(run(context, "validateBackupFileName_('archive_محطة_النور_20261210_120000.saqia')"), 'archive_محطة_النور_20261210_120000.saqia');
  assert.equal(run(context, "stationSlugFromBaseFileName_('base_محطة_النور.saqia')"), 'محطة_النور');
  assert.throws(() => run(context, "validateBackupFileName_('../bad.saqia')"), /INVALID_FILE_NAME/);
});

test('generated archives include the station name and a timestamp', () => {
  const { context } = makeContext();
  assert.match(
    run(context, "createArchiveFileName_('base_محطة_النور.saqia')"),
    /^archive_محطة_النور_20261210_120000_\d+\.saqia$/,
  );
});

test('base upload archives and verifies the new snapshot before replacing the base', () => {
  const archiveAt = source.indexOf('archiveFile = createVerifiedDriveFile_(archiveFolder, archiveName');
  const baseAt = source.indexOf('baseFile = createVerifiedDriveFile_(stationFolder, fileName');
  assert.ok(archiveAt >= 0 && baseAt > archiveAt, 'archive must be committed before base replacement');
  assert.match(source, /enforceArchiveRetention_\(archiveFolder\);/);
  assert.match(source, /maxArchiveCount: 10/);
});

test('archive retention keeps the newest ten and never deletes a base file', () => {
  const { context } = makeContext();
  const makeFile = (name, hour) => ({
    name, trashed: false,
    getName() { return this.name; },
    getLastUpdated() { return new Date(Date.UTC(2026, 11, 10, hour)); },
    getDateCreated() { return new Date(Date.UTC(2026, 11, 10, hour)); },
    setTrashed(value) { this.trashed = value; },
  });
  const files = Array.from({ length: 12 }, (_, index) =>
    makeFile('archive_محطة_' + String(index).padStart(2, '0') + '.saqia', index));
  const base = makeFile('base_محطة.saqia', 23);
  const allFiles = [...files, base];
  const folder = { getFiles() {
    let index = 0;
    return { hasNext() { return index < allFiles.length; }, next() { return allFiles[index++]; } };
  }};
  const enforce = run(context, 'enforceArchiveRetention_');
  enforce(folder);
  assert.equal(files.filter(file => !file.trashed).length, 10);
  assert.equal(files[0].trashed, true);
  assert.equal(files[1].trashed, true);
  assert.equal(base.trashed, false);
});

test('central account folders display station names and retain UID lookup metadata', () => {
  assert.match(source, /accountFolderDisplayName_\\(stationName, uid\\)/);
  assert.match(source, /saqia-firebase-uid:/);
  assert.match(source, /findAccountFolderByUid_/);
  assert.match(source, /findFolder_\\(root, 'uid_' \\+ uid\\)/);
  assert.match(source, /getOrCreateFolder_\\(userFolder, systemType\\)/);
});
