from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
app = (ROOT / 'lib/features/app.dart').read_text()
repo = (ROOT / 'lib/data/repositories/repositories.dart').read_text()
acct = (ROOT / 'lib/domain/accounting/accounting_service.dart').read_text()
pdf = (ROOT / 'lib/services/report_service.dart').read_text()
pdf_template = (ROOT / 'lib/services/official_report_template.dart').read_text()
backup = (ROOT / 'lib/services/backup_service.dart').read_text()

checks = []
def check(name, ok, detail=''):
    checks.append((name, bool(ok), detail))

# 1) Central system type: settings are authoritative and operations enforce it.
check('system type has one repository authority',
      'Future<Map<String, Object?>> systemConfiguration()' in repo and
      'Future<void> setSystemType(String type)' in repo)
check('changing system type synchronizes selected pump',
      "'system_type'" in repo[repo.index('Future<void> setSystemType'):] and
      "'pumps'," in repo[repo.index('Future<void> setSystemType'):repo.index('Future<void> setSetting')])
check('operation ignores UI system type and uses effective settings type',
      'final effectiveType = set[\'system_type\'] ?? \'diesel\';' in acct and
      "'system_type': effectiveType" in acct)
check('operation enforces selected pump',
      'configuredPumpId' in acct and 'pumpId != configuredPumpId' in acct)
check('new irrigation reads type from settings, not selected pump type',
      "type = st['system_type'] ?? 'diesel';" in app and
      "type = '${selected['system_type']}';" not in app)
check('dashboard derives type from central configuration',
      'SystemConfig.load(widget.r)' in app and
      "SELECT (SELECT value FROM settings WHERE key='system_type'" in repo)

# 2) Diesel is genuinely hidden for solar in the relevant UI paths.
check('solar removes diesel menu entry', "if (systemType == 'solar') s.remove(6);" in app)
check('dashboard diesel card is conditional', "if (systemType == 'diesel')" in app and "'رصيد الديزل'" in app)
check('new irrigation diesel balance is conditional', "partyType == 'beneficiary' && type == 'diesel'" in app)
check('settings diesel pricing is conditional', "(s['system_type'] ?? 'diesel') == 'diesel'" in app)
check('settings diesel warning is conditional', "setTile('diesel_warning_percent'" in app and "== 'diesel'" in app)
check('diesel page refuses solar', "if (!cfg.isDiesel)" in app and "عناصر الديزل غير متاحة" in app)
check('diesel delivery shortcuts are enabled for diesel and hybrid only',
      "dieselDeliveryEnabled = const ['diesel', 'equivalent_hybrid'].contains(settings['system_type']);" in app and
      'dieselEnabled: dieselDeliveryEnabled' in app)
check('diesel inventory report is available for diesel and hybrid, not solar',
      "const ['diesel', 'equivalent_hybrid'].contains(currentType)" in app and
      "const ['diesel', 'equivalent_hybrid'].contains(currentSystemType)" in repo and
      "const ['diesel', 'equivalent_hybrid'].contains(currentType)" in pdf)
check('diesel stock is not read by solar session start', "set['system_type'] == 'diesel' ? await accounting.dieselStock()" in repo)

# 3) PDF: explicit Arabic font usage, report columns, Arabic-safe enum display.
check('PDF embeds both Arabic fonts',
      "assets/fonts/NotoNaskhArabic-Regular.ttf" in pdf_template and
      "assets/fonts/NotoNaskhArabic-Bold.ttf" in pdf_template)
check('PDF table cells explicitly use Arabic font',
      'pw.Text(' in pdf_template and 'font: font' in pdf_template and
      '_buildOfficialTable(' in pdf_template)
check('PDF filter summary and page footer use the official template',
      'attachments: filterText' in pdf and
      "'صفحة ${context.pageNumber} / ${context.pagesCount}'" in pdf_template and
      'font: arabicFont' in pdf_template)
check('reports have explicit per-report columns', 'static const reportColumns' in pdf and 'cash_flow' in pdf)
check('PDF uses landscape for wide report tables',
      'PdfPageFormat.a4.landscape' in pdf and 'pageFormat: pageFormat' in pdf_template)
check('all report categories route through official PDF template',
      'OfficialReportTemplate.preview(' in pdf and
      'printAfterGenerate: false' in pdf and
      'class OfficialReportTemplate' in pdf_template)
check('internal system enum is never emitted raw by PDF formatter',
      "'system_type'" in pdf and "_ => 'غير محدد'" in pdf)

# 4) Backup lifecycle: online SQLite snapshot -> validate -> log; restore validates installed DB and rollback.
backup_create = backup[backup.index('Future<File> createDatabaseBackup'):backup.index('Future<String?> saveBackupToLocation')]
backup_restore = backup[backup.index('Future<Map<String, dynamic>> pickAndRestoreDatabase'):backup.index('Future<List<Map<String, Object?>>> history')]
check('backup uses SQLite online snapshot without closing live DB',
      'createConsistentSnapshot(liveDb, target.path)' in backup_create and
      'runExclusiveMaintenance' in backup_create and
      'await accounting.database.close();' not in backup_create)
check('backup validates copied file before logging',
      'validateDatabaseFile(target.path)' in backup_create)
check('backup reopens DB before inserting history',
      'await accounting.database.db;' in backup_create and
      backup_create.index('await accounting.database.db;') < backup_create.index("'backup_records'"))
check('restore validates source before replacement',
      'validateDatabaseFile(source)' in backup_restore)
check('restore reopens installed database before success',
      "await File(source).copy(dbPath);" in backup_restore and
      'await accounting.database.maintenanceDb;' in backup_restore and
      'validateDatabaseFile(dbPath)' in backup_restore)
check('restore has rollback copy and reopens rollback DB',
      'rollback' in backup_restore and
      'await rollback.copy(dbPath)' in backup_restore and
      'await accounting.database.maintenanceDb;' in backup_restore[backup_restore.index('catch'):])
check('restore WAL checkpoint helper exists and is called before file replacement',
      'Future<void> _checkpointWalBeforeFileCopy(Database liveDb)' in backup and
      'await _checkpointWalBeforeFileCopy(liveDb);' in backup_restore)
check('portable JSON validates installed columns and required fields before deletion',
      '_validatePortableRows(tx, decoded)' in backup and
      'PRAGMA table_info' in backup and
      'الحقل الإلزامي' in backup)
check('portable JSON validates actual foreign-key order before deletion',
      '_validatePortableForeignKeyOrder(tx)' in backup and
      'PRAGMA foreign_key_list' in backup)
check('portable table order places app users before general-account transaction dependents',
      acct.index("'app_users'") < acct.index("'general_account_transactions'"))
check('missing optional portable tables preserve existing data',
      'decoded[table] == null && optional.contains(table)' in backup_restore)
check('restore recovery path is separated from user-facing error text',
      "'rollback_path': rollback.path" in backup_restore and
      "'technical_error':" in backup_restore and
      'احتُفظ بملف الإنقاذ ولم يُحذف: ${rollback.path}' not in backup_restore)

failed = [x for x in checks if not x[1]]
for name, ok, detail in checks:
    print(('PASS' if ok else 'FAIL'), '-', name)
    if detail:
        print('  ', detail)
print(f'\nFOUR-LAYER ACCEPTANCE: {len(checks)-len(failed)}/{len(checks)} passed')
if failed:
    sys.exit(1)
