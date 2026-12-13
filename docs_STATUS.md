# SAQIA V6 Status

V6 is the continued `saqia_station_v2` source tree.

## Current verified static state
- Required specification tables: 25/25.
- Required reports: 24/24.
- Admin screens: 17/17 mapped to database/service operations by `tools/screen_db_audit.py`.
- SQL schema executes successfully in SQLite.
- Station-scoped entities have `station_id`.
- Financial API write paths use atomic transaction wrappers.
- API station ownership checks exist for station-scoped write paths.
- No API 501 placeholder was detected by the source verifier.

## Runtime limitation
Flutter SDK/Dart SDK is unavailable in this environment. Runtime UI interaction, `flutter analyze`, `flutter test`, `flutter build apk --debug`, `flutter build apk --release`, and `flutter build web` cannot honestly be marked PASS here.

V14: unified the user-facing concept of queue/booking into one turn workflow controlled by queue_type; validated by queue_booking_unified_audit.py (17/17).


## V15 accounting terminology status
- `له/عليه/متوازن` is now the single party-balance presentation layer.
- `مدين/دائن` remains reserved for journal/ledger accounting columns.
- Ambiguous user-facing `المتبقي` was removed from the main app and report field presentation.
- Worker/partner lists and reports now expose running balance direction.
- Beneficiary statement running balance includes opening + carried before period filtering.

## تعديلات الإصلاح المحاسبي (بعد المراجعة)
1. دفع عامل/شريك: ينقص الصندوق ويُقيَّد مدين حساب المستحقات / دائن الصندوق (كان معكوسًا). وتُحتسب «المدفوع» في لوحة التحكم وتقرير التدفق من قبوض المستفيدين فقط.
2. الديزل: لا ازدواج. تُحمَّل قيمة العجز فقط ما لم يكن تسليم الديزل رصيدًا ماليًا (فيُحمَّل الكامل ويُخصم الرصيد). السلفة التلقائية حركة كمية فقط بلا قيد نقدي ولا إضافة للرصيد.
3. رصيد ديزل المستفيد يشمل السلف، فلا تتضاعف السلفة التالية.
4. تجنّب التعليق المحتمل: قراءة الإعدادات قبل المعاملة، واستعمال auditTx داخل cancelExpense.
5. الإلغاء: قيد عكسي لكل قيود السقاية/المصروف، عكس الدفعة وإعادة رصيد الصندوق، وحذف حركات الديزل المرتبطة (مع حفظها في سجل التدقيق).
6. تاريخ القيد = تاريخ العملية (لا لحظة الحفظ).
7. سلفة الديزل اليدوية تُقيَّد من المخزون (1300) لا من الصندوق، وتسليم الديزل المعتبر رصيدًا ماليًا يُقيَّد دائنًا للمستفيد.
8. إصلاح تمرير bool إلى sqflite في override_waiting_period.

غير مشمول بعد: تقريب الأعداد العشرية، منع الانتظار للإدخال بتاريخ قديم، عبور منتصف الليل، ذرّية إنهاء الجلسة، التحويل بين صناديق مختلفة الحسابات، الأرصدة الافتتاحية للعمال/الشركاء، خادم server.dart (منطق منفصل).
لم يُشغَّل Flutter هنا: شغّل flutter analyze و flutter test. استعلامات SQL الجديدة فُحصت على SQLite حقيقية عبر tools/sql_logic_check.py.

## الدفعة الثانية من الإصلاحات
1. **التقريب:** كل مبالغ السقاية تُحسب بقسمة صحيحة (`divRound` / `amountForMinutes`)، ولترات/ساعة بدقة 3 خانات عشرية. زال خطأ مثل 23 دقيقة × 300 = 116 عند التقريب لأعلى.
2. **مدة الانتظار:** تُفحص أقرب سقاية سابقة وأقرب لاحقة، فلا يُرفض الإدخال بتاريخ قديم خطأً، ولا يُسمح بسقاية قريبة جدًا قبل لاحقة.
3. **عبور منتصف الليل:** تُنقل النهاية ليوم تالٍ مرة واحدة قبل الفحص والحفظ (`endDt`)، فلا يُحفظ `end_datetime` أصغر من البداية.
4. **إنهاء الجلسة ذرّي:** تُنهى الجلسة داخل نفس معاملة تسجيل السقاية (مع `diesel_after` بعد حركات الاستهلاك). عند أي فشل تبقى «تعمل» ويمكن إعادة المحاولة.
5. **أرصدة العمال/الشركاء:** الرصيد الافتتاحي والمرحّل داخلان في الرصيد، وقوائم العمال/الشركاء، وملخص الطرف، وكشف الحساب الجاري، و`worker_due` في لوحة التحكم.
6. **التحويل بين الصناديق:** حساب كل صندوق يُشتق من طريقة الدفع المرتبطة به (نقد 1000 / بنك 1100 / محفظة 1120). التحويل الافتتاحي يقابله 3000 (الأرصدة الافتتاحية). يُمنع التحويل لنفس الصندوق أو من صندوق غير موجود.
فحص: `python3 tools/rounding_and_sql_check.py`. لم يُشغَّل Flutter هنا.

## V23 (إصلاحات بعد المراجعة)
1. **ترجمة:** إغلاق كتلة `if (oldV < 10)` في database.dart؛ إزالة التعريف المكرر لـ `_round` وتسمية معالج المسار `_journalReport` في الخادم؛ إصلاح اقتباس `status='completed'`؛ تصحيح مسار `/reports/<name>`؛ إزالة `dependency_overrides` المشيرة إلى `third_party/` غير الموجود.
2. **توحيد قيود العامل/الشريك مع كشوفهم:** سقاية العامل تُقيَّد مدين 2100 والشريك مدين 2200 (بدل 1200)، فيطابق الأستاذ الكشف الفرعي. الإلغاء يعكس بحركة مقابلة (`irrigation_reversal` للعامل، `contribution` للشريك) بدل حذف حركة العامل. أنواع حركات العامل غير المقيَّدة محاسبيًا مرفوضة (التطبيق والخادم). الدفعة المرافقة للسقاية للمستفيد فقط.
   - **البيانات القديمة:** سقايات العامل/الشريك المسجلة قبل V23 مقيَّدة على 1200؛ تحتاج قيد تسوية يدويًا (مدين 2100/2200، دائن 1200 لكل طرف).
3. **النسخة المحمولة JSON:** تشمل الآن `cloud_periods` و`period_closures` و`beneficiary_auth_codes` و`beneficiary_sessions` و`notification_templates` (قائمة موحّدة `AccountingService.portableTables`). الملفات القديمة تُقبل، ولا تُفتح الفترات المغلقة عند استعادتها.
لم يُشغَّل Flutter هنا: شغّل flutter pub get && flutter analyze && flutter test.

## V23.1 (فحص ترابط الشاشات والبيانات)
مُصلَح: `snoozed_until` في مخطط التثبيت الجديد؛ شاشة قياس الأداء (كانت تستعلم عمودًا غير موجود)؛ كشف المستفيد (رصيد جارٍ يطابق beneficiaryBalance + أعمدة description/debit/credit)؛
تقرير المحتاجين (balance)؛ تقريرا العامل والشريك (description)؛ فلتر «إلى» في الدفتر (يشمل اليوم كاملًا)؛ «المتبقي» في لوحة التحكم (صافي أرصدة المستفيدين).
مفتوح (يحتاج قرارًا): رصيد افتتاح الصندوق بلا قيد؛ إشارة «تسليم الديزل»؛ تطبيق المستفيد غير موصول بنقطة دخول ولا بالتطبيق الإداري؛ الدور الدائري لا يدور؛ إعدادات بلا أثر؛ تقرير طرق الدفع يجمع الداخل والخارج.

## V24 (إصلاحات الأرقام والوظائف الناقصة)
- الصندوق تابع لطريقة الدفع (مصدر واحد: `cashboxes.ledger_account_code`) في الدفعات والمصروفات والديزل والتحويل؛ التعارض يُرفض. ترحيل قاعدة الإصدار 13.
- الرصيد الافتتاحي للصندوق والمستفيد يُقيَّد في الأستاذ (3000/3100)، وتعديله يقيّد قيد فرق.
- حذف المستفيد/العامل/الشريك مرفوض برصيد غير صفر؛ `worker_due` للنشطين فقط.
- الشريك: عكس السقاية نوع `irrigation_reversal` لا `contribution`؛ «المدفوع» = الدفعات فقط؛ تواريخ حركات السقاية = تاريخ البدء.
- صيغة رصيد المستفيد في `balance_sql.dart` (الخادم له نسخته المنفصلة).
- إلغاء: السقاية، المصروف، الدفعة، حركة الديزل، الحجز؛ تعديل/حذف الصناديق وطرق الدفع؛ منع الرصيد السالب عند عكس قبض؛ `postponeSession` للجلسات قيد التشغيل فقط.
- إعدادات فُعِّلت: app_name, reduced_motion, popup/sound_notifications, time_source (+server_url ومسار /api/v1/time), manager_override_required, absence_policy, week_start, financial_year_start.
- لم يُشغَّل Flutter هنا: شغّل `flutter pub get && flutter analyze && flutter test`.


## 2026-11-28 — عرض رصيد الديزل فوق بطاقات النوع الثالث

- **الطلب:** إظهار رصيد الديزل (له/عليه باللترات) فوق بطاقات المستفيد والشريك والعامل في النوع الثالث، بنفس عرض منظومة الديزل.
- **التنفيذ:** تم تعديل `PartyDieselBalance.loadRows` لقراءة رصيد الطرف من سجل حركات الديزل عند `diesel` و`equivalent_hybrid`، مع استمرار إخفائه في النظام الشمسي فقط. عرض البطاقة يستخدم مكون الرصيد الحالي؛ لا تُنشأ قيود ولا يتغير الحساب.
- **الاختبار:** أضيف اختبار يثبت تحميل أرصدة الأطراف الثلاثة في النوع الثالث، والتأكد من عدم تحميلها للنظام الشمسي.
- **التحقق:** ينتظر اكتمال GitHub Actions على الفرع `feature/app-audio-system`.


## 2026-11-28 — فلاتر فترة تقارير PDF بطاقات الأطراف

- الطلب: في جميع أنواع المنظومات، إضافة فلتر «من/إلى» في قائمة PDF فوق بطاقات المستفيد والعامل والشريك وربطه بجميع التقارير التي تظهر في القائمة.
- التنفيذ: اختيار الفترة (اختياري) من نفس قائمة PDF، مع إمكانية مسحها والتحقق من عدم عكس التاريخين. الفترة المختارة تمر إلى تقرير السقايات، كشف الحساب، تقرير الديزل، الحركات النقدية، وتقارير النوع الثالث الشمسية/الديزل؛ العرض والضغط المطوّل للمشاركة يستخدمان الفترة نفسها.
- التوثيق التفصيلي: `docs/PARTY_PDF_DATE_FILTERS_2026-11-28.md`.
- الاختبارات: تم تحديث اختبار قائمة PDF للتحقق من حقلي الفترة، واختبار callback لتوقيعه الجديد؛ التحقق عبر CI بانتظار.


## 2026-11-28 — إصلاح فشل اختبار قائمة PDF بعد إضافة فلاتر التاريخ

- تحليل فشل Build run `46153465833`: Flutter analyze نجح، لكن اختبار Flutter فشل في اختبارين فقط ضمن `party_quick_actions_test.dart` لأن قائمة PDF أصبحت أطول بعد إضافة حقول التاريخ، وكان زر تقرير الديزل خارج مجال العرض ولم يقم الاختبار بتمرير القائمة إليه.
- إصلاح الاختبار بإضافة `tester.ensureVisible(button)` قبل tap/longPress، مع انتظار استقرار العرض. هذا فشل اختبار تفاعلي بسبب تغير طول الواجهة، وليس خطأ تحليل أو كود تقرير.
- commit الإصلاح: `6bd53ee8859053ae1463d92713d83ebf4f01ac88`.
- إعادة التحقق عبر Actions على commit الإصلاح ما زالت بانتظار ظهور نتائج التشغيل.


## 2026-11-28 — التقرير المالي العام للمنظومة

- أُضيف تقرير مستقل باسم `global_financial` إلى قائمة التقارير، مع شاشة تاريخ من/إلى وخيار كل الفترة، عبر `GlobalFinancialReportPage`.
- يعرض إيراد السقايات المنفذة فقط في الفترة، والقبوضات الفعلية خلال الفترة بما فيها تحصيل الديون السابقة، ومصروفات المحطة المرحّلة، وصافي القبوضات بعد المصروفات أو العجز.
- أرصدة المستفيدين محسوبة حتى نهاية الفترة؛ إجمالي المستحق يجمع الأرصدة الموجبة فقط، ويظل رصيد «له» ظاهرًا على الطرف دون أن يخصم من إجمالي المستحقين الآخرين.
- تقدير القبض من الدين السابق يحسب سقف القبض لكل مستفيد على حدة؛ لا يغيّر الدفعات أو قيود المحاسبة. تم استخدام `AccountingCalculations.partnerDistributionAmounts` لحساب حصص الشركاء، مع صفر حصص عند العجز. الحصص لا تسجل صرفًا.
- الشاشة وPDF يستخدمان snapshot واحدة. PDF رسمي واحد يضم جدول المستفيدين ثم جدول الشركاء. أضيف دعم الأقسام ذات الجداول الإضافية في القالب الرسمي، دون تغيير التقارير الأخرى.
- أضيف اختبار حسابي في `test/global_financial_report_math_test.dart` وتوثيق تفصيلي في `docs/GLOBAL_FINANCIAL_REPORT_2026-11-28.md`.
- **التحقق:** GitHub Actions (Flutter Analyze وBuild Flutter APK) انطلقت على الفرع؛ النتائج ما زالت قيد الانتظار عند كتابة هذا التوثيق. لم يُشغّل Flutter محليًا.


## خطة النسخ الاحتياطي السحابي التلقائي

- الخطة المعمارية والتقسيم المرحلي والتشفير وGoogle Drive للمستخدم والنسخة المركزية والاستعادة على جهاز جديد وإصلاح النسخة التالفة: [`docs/AUTOMATIC_CLOUD_BACKUP_RESTORE_PLAN.md`](docs/AUTOMATIC_CLOUD_BACKUP_RESTORE_PLAN.md).
- الحالة: توثيق/تخطيط فقط؛ التنفيذ غير موجود بعد ويجب البدء بمرحلة تدقيق (Phase 0) على الفرع المستهدف.


## 2026-11-29 — إصلاح صوت الوقت القديم

- تم إصلاح طابور إعلان وقت البداية والنهاية في Android: FIFO وعدم قطع الإعلان السابق عند اختيار وقت جديد، وإعادة إعلان الوقت كاملًا بعد تنبيهات ERP التي تقاطعه.
- اختبار Flutter جديد يثبت أن البداية والنهاية تصلان إلى قناة الصوت؛ آخر SHA للكود `91b0d91135d219c9fc5026839f085db85c38eb94`؛ يتضمن fallback عربي TTS وحماية generation-token للـ callbacks المتأخرة. استعلامات CI المتاحة لا تعرض statuses أو workflow runs لهذا الفرع/commit؛ لذلك CI والبناء والاستماع على جهاز حقيقي **غير متحقق**.
- التفاصيل في `docs/irrigation-time-voice.md` وسجل العمل الإلزامي.


## إصلاح صوت وقت السقاية — 2026-11-29 (متابعة)
- إصلاح generation-token/identity guard لجميع callbacks غير المتزامنة في Android MediaPlayer ومؤقت قص الصمت لمنع callback قديمة من التداخل مع إعلان أحدث.
- Cache marker للمقاطع البديلة إلى v2 لإعادة استخراج الأصول بعد التحديث.
- الكود SHA: `d7831a9aa514d04d9d6b525cd5be289de291a661`. توثيق مفصل في `docs/audio-system.md` و`docs/irrigation-time-voice.md` وسجل العمل.
- CI وAPK والاستماع على الهاتف: غير متحقق حتى تظهر أدلة فعلية.


## 2026-11-29 — إصلاح موثوقية صوت وقت السقاية (متابعة)
- Android MethodChannel لا يقر نجاحًا عند enqueue؛ النتيجة مؤجلة حتى اكتمال MP3 أو TTS، والفشل يعيد false ليتبع Flutter fallback.
- FIFO/interruption preserves pending result; teardown completes active and queued requests as failure.
- cache time clips validates exact 76 expected names and non-empty files, marker v3.
- Build workflow validates original bundle, 5 replacements, final overlay, and ffprobe for all final clips. CI وdevice playback still must be verified.


## متابعة موثوقية fallback — 2026-11-29
- عدم توفر بيانات/دعم اللغة العربية في Android TTS يعيد false، لا نجاحًا، لكي يطلق Flutter fallback.
- TTS callbacks لا تتقدم في FIFO إلا إذا كان utteranceId مطابقًا للإعلان الحالي.

- TTS callback بلا معرف يفشل الإعلان الجاري لتفادي تعليق FIFO؛ المعرفات القديمة/غير المطابقة تتجاهل.
