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

test('missing ALLOWED_UIDS blocks a new claim without writing a row', () => {
  const { context, writes } = makeContext();
  assert.throws(
    () => run(context,
      "findOrCreateStationBindingLocked_(" +
      "'sheet-id'," +
      "'12345678-1234-4234-8234-123456789abc'," +
      "'solar'," +
      "'new-firebase-uid'," +
      "{ getProperty() { return ''; } })"),
    /STATION_CLAIM_ALLOWLIST_NOT_CONFIGURED/,
  );
  assert.equal(writes.length, 0);
});

test('allowlisted UID can claim once and existing binding remains usable', () => {
  const newClaim = makeContext();
  const created = run(newClaim.context,
    "findOrCreateStationBindingLocked_(" +
    "'sheet-id'," +
    "'12345678-1234-4234-8234-123456789abc'," +
    "'solar'," +
    "'approved-uid'," +
    "{ getProperty(key) { return key === 'ALLOWED_UIDS' ? 'other-uid, approved-uid' : null; } })");
  assert.equal(created.stationUuid, '12345678-1234-4234-8234-123456789abc');
  assert.equal(newClaim.writes.length, 1);

  const existing = makeContext({
    rows: [['12345678-1234-4234-8234-123456789abc', 'already-bound-uid', 'solar']],
  });
  const unchanged = run(existing.context,
    "findOrCreateStationBindingLocked_(" +
    "'sheet-id'," +
    "'12345678-1234-4234-8234-123456789abc'," +
    "'solar'," +
    "'already-bound-uid'," +
    "{ getProperty() { return ''; } })");
  assert.equal(unchanged.stationUuid, '12345678-1234-4234-8234-123456789abc');
  assert.equal(existing.writes.length, 0);
});
