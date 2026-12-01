# متطلب سجل الطفّي في الفورم السريع — 2026-12-01

## المطلوب المؤكد من المستخدم
- في الفورم السريع يوجد اختيار نوع الإدخال: **سقاية** أو **طفّي**.
- عند اختيار سقاية: يبقى الفورم السريع الحالي بكل حقوله وسلوك حفظه كما هو دون تغيير.
- عند اختيار طفّي: يعرض نموذجًا مستقلًا لتاريخ/وقت البداية والنهاية، ولا يعرض اختيار مستفيد أو شريك أو عامل.
- الاسم/الطرف في العرض والسجل والفاتورة يكون النص **طافية**.
- الطفّي ليس تسقية: لا يسجل في irrigations، ولا يحتسب دقائق ري أو قيمة مياه أو ديزل، ولا يخصم/يضيف أرصدة ولا ينشئ قيدًا ماليًا.
- إدخال يدوي فقط؛ لا أزرار تشغيل/إيقاف، ولا متابعة تلقائية.
- يعرض سجل الطفّي بحسب التاريخ، ويظهر في PDF/تقرير الفواتير كفترة «طافية من … إلى …».

## نقطة الكود التي تم تحديدها
- الملف: `lib/features/app.dart`
- الدالة: `_NewIrrigationState.openQuickForm()`
- يبدأ الحوار الحالي بعنوان «سقاية جديدة» ويدعم البحث واختيار طرف، اختيار بداية ونهاية، خصم دقائق/غيم، ثم يستدعي `save(keepQuickForm: true)`.
- يجب عدم تغيير مسار حفظ السقاية الحالي أو استدعائه عند تسجيل الطفّي.

## تصميم التنفيذ المطلوب (مستقل)
1. إنشاء جدول مستقل لتسجيل الطفّي (station-scoped) يتضمن: id, station_id, pump_id إن كانت المضخة جزءًا من نطاق عرض التقرير, date, start_datetime, end_datetime, notes, created_at, updated_at. لا FK لأي طرف.
2. ترقية SQLite version من 41 إلى 42 مع migration آمنة و`CREATE TABLE IF NOT EXISTS` وفهرس station/date/time. إنشاء الجدول أيضًا في إنشاء قاعدة جديدة.
3. حفظ/قراءة/حذف/تعديل الطفّي من خلال repository/database APIs، مع عزل station.
4. في الفورم السريع إضافة اختيار نوع الإدخال أعلى النموذج. اختيار «سقاية» يبقي الفورم الحالي بدون تغييرات. اختيار «طفّي» يبدل المحتوى إلى وقت بداية ونهاية + ملاحظة اختيارية وحفظ، بلا party picker.
5. إضافة سجل الطفّي إلى عرض السجلات والتقرير/PDF حسب الفترة، مع عنوان/اسم ظاهر «طافية» وتفاصيل الفترة. يجب التأكد من ظهورها في تقرير الفواتير المقصود من المستخدم.
6. اختبار migration من v41 إلى v42، واختبارات حفظ وعرض وPDF/عدم وجود أثر محاسبي، واختبار أن الفورم العادي ومسار save irrigation لم يتغيرا.

## الحالة
- مراجعة بنية المشروع عبر GitHub remote تمت وتحديد الفورم الحالي.
- **تصحيح مهم:** اتصال GitHub المباشر يعمل ويمكن قراءة وكتابة ملفات الفرع عبر GitHub API؛ فشل تنزيل/clone محلي لا يمنع تعديل ملفات الفرع مباشرة.
- **لم يتم إجراء أي تعديل برمجي أو تشغيل اختبار أو ادعاء نجاح بناء.**
- التنفيذ يمكن أن يتم مباشرة على الفرع عبر GitHub API. لكن لا تتوفر بيئة Flutter محلية في هذه الجلسة لتشغيل Analyze/tests/build؛ لذلك يلزم الاعتماد على Actions للتحقق من كل دفعة، ولا يجوز إعلان اكتمال دون نتائج CI.
- فحص إضافي أكد أن المزامنة تتطلب إدخال كيان جديد في قائمة sync entities في `server/lib/server.dart`، ومعالج أحداث مزامنة، وتضمينه في Outbox/BusinessSyncPayload/Inbox، إضافة إلى المخطط المحلي؛ لا يكفي إنشاء جدول محلي لأن السجلات يجب ألا تضيع بين الأجهزة.


## Implementation progress (2026-12-01)

### Implemented in `feature/app-audio-system`
- Quick form now switches between **سقاية** and **طفّي**. The existing irrigation branch and save flow remain unchanged.
- Downtime form stores start/end date-time and optional notes. It is station-scoped and has no beneficiary/worker/partner reference.
- Local SQLite schema upgraded to v42; standalone `downtime_records` table and station/date index added.
- Local sync Outbox trigger and Inbox allowlist/projection support added for downtime records.
- Server-side sync entity and station-scoped create/update validation added; invalid time intervals are rejected. No accounting or irrigation handler is called.
- Invoices report screen has a separate downtime section; invoices PDF includes `طافية` rows with start/end times, but the downtime rows are excluded from invoice counts, amount/paid totals, irrigation minutes, and diesel calculations.
- Tests added for local Outbox, Inbox projection, migration schema, and server station-scoped sync/interval validation. CI workflow now runs focused downtime sync tests.

### Commit checkpoints
- `8895b185` quick form mode and standalone downtime save
- `222e82f5` database schema v42 + sync triggers
- `26e3ff23` Inbox allowlist
- `4af3d263` server sync entity
- `d1be4b6f` invoices PDF downtime rows (followed by scope corrections)
- `a898d44c` invoice report screen downtime display
- `ef849dcb` migration expectation updated to v42
- `8b00361c` local Outbox isolation test
- `aef06101` scope/resilience fixes; Flutter Analyze workflow passed on this commit
- `75db48f8` focused tests added to CI workflow (latest checkpoint)

### Verification
- Flutter Analyze workflow completed **successfully** on commit `aef06101`, including accounting integration tests and full `flutter analyze`.
- The APK build and the newly added focused local/server downtime sync tests are still running on the latest branch checkpoint; do not declare release/build complete until those finish.
- Earlier failures were from intermediate commits: (1) stale migration test expecting schema v41, fixed to v42; (2) downtime PDF rows initially had a misplaced query, corrected and Analyze passed afterwards.

### Remaining
- Wait for latest Analyze run with the focused Outbox/Inbox/server tests and latest APK build.
- Fix any newly surfaced failures, rerun CI, and confirm the final branch head.
- No PR created; no main merge; no release artifact confirmed yet.

