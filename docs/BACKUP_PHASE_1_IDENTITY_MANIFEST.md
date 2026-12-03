# Phase 1 — هوية المحطة وبيانات تعريف النسخة

- الفرع: `feature/ai-development`
- الحالة: **تأسيس محلي أولي؛ لا يتضمن ربط ملكية خادمي أو Cloud upload.**

## ما أضيف

1. `lib/services/station_backup_identity.dart` ينشئ UUID واحداً في إعداد SQLite `backup_station_uuid` عند الحاجة، ويعيد القيمة نفسها في المرات التالية.
2. `BackupService.createDatabaseBackup()` يضيف/يحدّث جدول `backup_manifest` داخل snapshot المنسوخة فقط (ويستبدل manifest سابقاً إذا كانت النسخة قد استُعيدت من snapshot قديم)، ويحتوي:
   - `backup_id` UUID فريد لكل نسخة.
   - `station_uuid` هوية قاعدة المحطة.
   - `system_type` النوع الحالي.
   - `created_at_utc` وقت الإنشاء UTC.
   - `database_user_version` إصدار مخطط SQLite.
   - `manifest_version` إصدار صيغة manifest (حالياً 1).
3. فحص SQLite يتحقق من وجود صف manifest واحد متكامل إذا كان الجدول موجوداً، ويتحقق من توافق نوع المنظومة، ومن تطابق station UUID المتوقع عند إنشاء النسخة.
4. اختبار التكامل يفحص أن manifest موجود داخل النسخة وأن UUID يطابق قاعدة التشغيل.

## الحدود الأمنية

- UUID مخزن محلياً في SQLite؛ لا يعدّ إثبات ملكية server-authenticated ولا يمنع المستخدم من تعديل ملف قاعدة البيانات خارج التطبيق.
- النسخ القديمة دون manifest تبقى مقبولة لأغراض التوافق المحلي.
- لم تُنفذ بعد hash خارجية للحزمة، أو تشفير، أو OAuth، أو Drive upload/download، أو الاستعادة التلقائية.
- لا يجوز اعتبار هذه الخطوة جاهزية النسخ السحابي؛ قبل Drive يلزم اختبار CI، ثم تصميم حزمة manifest/hash مستقلة لا تتأثر بتعديل قاعدة التشغيل، ومراجعة تدفق restore لهوية محطة جديدة.

## ملفات التنفيذ

- `lib/services/station_backup_identity.dart`
- `lib/services/backup_service.dart`
- `test/accounting_integration_test.dart`

## تحديث 2026-12-03 — مرحلة Drive الشخصية

بعد أساس الهوية، أُضيفت مرحلة تالية في docs/AUTOMATIC_CLOUD_BACKUP_RESTORE_PLAN.md:
- الحزمة المشفرة AES-256-GCM / PBKDF2، ولا تُرفع قاعدة SQLite الخام.
- رفع يدوي إلى Google Drive الشخصي وتنزيل/استعادة أحدث نسخة لهوية المحطة نفسها.
- لا تزال الملكية الخادمية، والاستعادة لجهاز جديد، والجدولة/الطابور التلقائي، والوجهة المركزية خارج نطاق التنفيذ الحالي.
- راجع سجل الإنجاز في docs/SYNC_ACCOUNTING_READINESS_AND_WORK_LEDGER.md ونتائج Actions قبل اعتمادها.
