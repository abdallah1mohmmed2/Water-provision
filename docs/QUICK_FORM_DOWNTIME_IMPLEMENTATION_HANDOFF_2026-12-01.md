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
- Quick form switches between **سقاية** and **طفّي**. The existing irrigation controls and save flow remain intact.
- Downtime form accepts start/end date-time and optional notes; it has no beneficiary/worker/partner links.
- Local SQLite upgraded to v42, station-scoped `downtime_records` table, date index and sync triggers.
- Outbox/Inbox allowlist and projection support added; server sync create/update validates UUID, station ownership and valid chronological interval.
- Invoices screen shows a separate `فترات الطفّي` section; invoices PDF adds `طافية` rows with start/end times and optional notes. Downtime is excluded from invoice count, monetary totals, irrigation minutes and diesel calculations.
- Tests added for migration schema, local Outbox isolation, Inbox projection, and server sync station isolation/invalid intervals.
- CI now runs the focused server + local Outbox/Inbox downtime tests.

### Commit checkpoints
- `8895b185` quick form mode and standalone downtime save
- `222e82f5` local DB v42 and sync triggers
- `26e3ff23` Inbox allowlist
- `4af3d263` server sync entity (later repaired in `5799109e`)
- `d1be4b6f` PDF downtime rows (query scope later corrected)
- `a898d44c` invoice screen downtime section
- `ef849dcb` migration expectation v42
- `8b00361c` local Outbox isolation test
- `2e838fa2` server protocol tests
- `75db48f8` focused tests added to CI
- `5799109e` corrected server sync handler syntax

### Verification
- **Flutter Analyze workflow passed** on commit `5799109e` (run #3165), including the focused downtime tests, existing accounting integration tests, and full `flutter analyze`.
- The focused server sync test passed on this commit: create + station isolation + rejection of invalid intervals.
- Focused local Outbox and Inbox tests passed on this commit.
- Latest signed Android Release APK build is still running. Release artifact/signature are not yet confirmed.
- Intermediate CI failures were investigated and fixed: schema test expecting v41, misplaced PDF query, and malformed server handler syntax. The passing Analyze run is after these fixes.

### Remaining
- Wait for the latest signed APK build and verify its artifact/signature.
- If the latest APK workflow reports failures, diagnose and fix before marking the feature complete.
- No PR created; no main merge.


## تحسين نموذج التسقية عند فتحه من بطاقة شخص — 2026-12-01

- أضيف قفل اختيار الطرف عند فتح نموذج التسقية السريع مع `initialPartyType` و`initialPartyId` من بطاقة المستفيد أو العامل أو الشريك.
- في هذا السياق فقط، يتم إخفاء حقل البحث وقائمة نتائج الأسماء، ويظهر اسم الشخص المحدد ونوعه.
- يبقى الطرف نفسه محددًا بعد حفظ سقاية عند متابعة إضافة سقاية أخرى داخل النموذج السريع.
- النموذج العام الذي لا يحمل طرفًا ابتدائيًا يحتفظ بالبحث والقائمة وسلوك اختيار الطرف كما كان.
- لم يتغير مسار حفظ السقاية أو حساب الوقت/المبالغ أو منطق الطفّي.
