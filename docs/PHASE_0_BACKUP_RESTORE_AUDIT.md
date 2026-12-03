# تدقيق المرحلة صفر — النسخ الاحتياطي والاستعادة

- الفرع: `feature/ai-development`
- مرجع الخطة: [AUTOMATIC_CLOUD_BACKUP_RESTORE_PLAN.md](AUTOMATIC_CLOUD_BACKUP_RESTORE_PLAN.md)
- تاريخ التدقيق: 2026-12-03
- الحالة: **تقرير أولي؛ تدقيق المرحلة صفر لم يكتمل بعد. لا يبدأ تنفيذ Cloud قبل إغلاق عناصر التدقيق أدناه.**

## 1. ما تم التحقق منه

- تم التحقق من وجود الفرع `feature/ai-development`.
- تمت قراءة خطة النسخ والاستعادة من هذا الفرع.
- تمت مراجعة `lib/services/backup_service.dart` مباشرة من الفرع.
- حالة CI على commit الأساس الذي جرى التحقق منه `4059aa800b3211b8e3108bcb55a8a8f7bf00787b`:
  - Flutter Analyze: ناجح.
  - SonarCloud: ناجح.
  - Build Flutter APK (push): قيد التنفيذ وقت الفحص.
  - Build (pull request): قيد التنفيذ وقت الفحص.
  - لا توجد status checks ظاهرة في combined commit status؛ نتائج Actions أعلاه هي مصدر الحالة.

## 2. الموجود في BackupService

الخدمة المحلية الحالية تشمل:
- إنشاء نسخة SQLite محلية، وحفظها عبر File Picker أو مشاركتها.
- Portable JSON export/restore.
- فحص SQLite header والجداول المطلوبة.
- `PRAGMA integrity_check` و`foreign_key_check`.
- فحص `system_type` ورفض اختلاف النوع في الاستعادة.
- إنشاء نسخة rollback قبل الاستعادة ومحاولة إرجاعها عند الفشل.
- سجل محلي لعمليات النسخ والاستعادة.

هذه ميزات محلية موجودة ويجب الحفاظ عليها وتوسعتها بعد اختبارها، لا إعادة كتابتها دون سبب.

## 3. ملاحظات ومخاطر من الملف المفحوص

1. **هوية المحطة:** التحقق الحالي داخل الملف يركز على `system_type`. لا يظهر في مسار النسخ/التحقق manifest يربط النسخة بمعرّف محطة ثابت غير قابل للتغيير. اسم المحطة يدخل في اسم الملف فقط، ولا يصلح كضمان هوية.
2. **جهاز جديد:** الاستعادة تقرأ نوع المنظومة الحالي من الإعدادات، وتستخدم `diesel` إذا لم يوجد الإعداد. هذا fallback غير كافٍ لمسار استعادة جهاز جديد لمحطة شمسية أو هجينة؛ يجب الحصول على الهوية والنوع من تسجيل موثوق قبل اختيار النسخة.
3. **اتساق snapshot:** المسار ينفذ WAL checkpoint ثم يغلق اتصال قاعدة البيانات وينسخ ملف DB. يلزم اختبار فشل النسخ، وإعادة فتح قاعدة البيانات في كل مسار خطأ، وتقييم آلية SQLite snapshot أكثر أماناً دون توقف غير ضروري.
4. **Rollback:** توجد محاولة rollback، لكن يجب اختبارها فعلياً عند فشل النسخ/الفتح/التحقق بعد الاستبدال، بما في ذلك WAL/SHM وحالة الخدمة.
5. **Portable JSON:** لا يظهر في مسار البناء والتحقق من JSON ضمان manifest موحد يحوي station UUID وsystem type وإصدار schema وبصمة الملف.
6. **Cloud:** لم يثبت من الملف الذي تمت مراجعته وجود Cloud upload، تشفير الحزمة، destination status، scheduler، repair lifecycle، أو auto-restore. هذا حكم على الخدمة المفحوصة فقط، وليس بعد تدقيق كل ملفات المشروع.

## 4. عناصر Phase 0 التي ما زالت مفتوحة

- [ ] مراجعة schema وإعدادات `settings` وتحديد مصدر هوية المحطة الثابتة.
- [ ] مراجعة التسجيل/التفعيل والمصادقة وربط الحساب بالمحطة.
- [ ] مراجعة خادم Shelf/API: المصادقة، صلاحيات المحطة، عزل البيانات، ووجود أي مسارات backup حالية.
- [ ] مراجعة التطبيق وإدارة قاعدة البيانات وWAL ودورة فتح/إغلاق الاتصال.
- [ ] مراجعة `pubspec.yaml` وAndroid manifest/background scheduling لمعرفة الاعتماديات والقيود الفعلية.
- [ ] مراجعة جميع مسارات backup/restore وواجهاتها وtests الحالية.
- [ ] إعداد file-by-file implementation map واختبارات قبول مرتبطة بالملفات الفعلية.
- [ ] تحديث حالة CI بعد انتهاء عمليتي Build الجاريتين.

## 5. بوابة الانتقال

لا يبدأ رفع النسخ إلى Google Drive ولا إنشاء backend backup endpoints قبل:
1. إكمال البنود المفتوحة.
2. اعتماد مصدر موثوق لـ station UUID وimmutable system type.
3. تحديد طريقة snapshot/rollback المختبرة.
4. إعداد خريطة الملفات والاختبارات والتبعيات، مع التمييز بين الموجود والفجوات.

## 6. الاختبارات المطلوبة لتثبيت نتائج هذا التدقيق

- إنشاء snapshot أثناء وجود WAL وعمليات قاعدة بيانات فعالة، والتحقق من سلامتها.
- فشل النسخ أو انقطاع التطبيق لا يترك AccountingService في اتصال مغلق.
- فشل الاستعادة بعد إغلاق DB أو بعد استبدال الملف يعيد القاعدة السابقة سليمة.
- محطة Diesel/Solar/Hybrid تستعيد فقط نسخة محطة مطابقة من الهوية والنوع.
- قاعدة محلية ممتلئة لا تستبدل تلقائياً.
- نسخة SQLite أو JSON ناقصة/تالفة أو ذات schema غير مدعوم ترفض دون تغيير قاعدة التشغيل.

---

# استكمال التدقيق — الهوية والمصادقة والخادم وقاعدة البيانات وAndroid

- تاريخ الاستكمال: 2026-12-03
- الحالة: **اكتمل فحص المصادر الرئيسية لهذه المحاور على مستوى الكود.** لم تُنفذ ميزة النسخ السحابي، ولم تُجرَ اختبارات تشغيلية أو مراجعة إعدادات نشر سرية/سحابية خارج ما يظهر في المستودع.

## 7. هوية المحطة — النتيجة

### الموجود
- `lib/data/local/global_identity.dart` ينشئ UUIDs عالمية لسجلات متعددة، ويشمل جدول `stations` ضمن نطاقه.
- قاعدة SQLite تستخدم `stations.id` رقمياً، و`pumps.station_id` و`app_users.station_id` لربط المستخدمين والبيانات بالمحطة.
- النوع محفوظ في `pumps.system_type` و`settings.system_type`، مع الأنواع الثلاثة المعروفة.

### الفجوة المؤكدة
- UUID الخاص بسجل station في `sync_global_identities` هو هوية مزامنة محلية للسجل، ولم يظهر في BackupService أو في عقد مصادقة/تسجيل محطة موثوق باعتباره station identity ثابتاً مُسجلاً server-side.
- لا يوجد في المسار المفحوص manifest للنسخة يربط backup بـ station UUID موثوق + immutable system type + schema/version + hashes.
- بيانات seed الافتراضية تنشئ محطة رقم 1 ومضخة Diesel افتراضية. لا يجوز استخدام هذا fallback لتحديد محطة جهاز جديد أثناء recovery.
- الاسم/الهاتف/العنوان لا تصلح مفاتيح هوية أو ضمان عزل.

**قرار مطلوب قبل Cloud:** اعتماد Station UUID غير قابل للتغيير، وتسجيل/ربط مركزي موثوق به مع الحساب ونوع المنظومة؛ منع تعديل الهوية والنوع بواسطة محتوى النسخة أو client request.

## 8. المصادقة والتفعيل — النتيجة

### الموجود
- `lib/features/auth/firebase_access_gate.dart` يفرض Firebase Authentication بوابة تفعيل على Android.
- `lib/firebase/station_firebase_config.dart` يقيد إعداد Firebase بمشروع pilot محدد، وغياب الإعداد يبقي التطبيق المحلي/Offline متاحاً مع بوابة مقفلة.
- `AdminService` يستخدم حسابات محلية، وتخزين كلمات المرور عبر PasswordHasher/Argon2id.
- `server/lib/server.dart` يصدر JWT للمدير لمدة 12 ساعة ويضم userId وstationId وrole؛ ويعيد التحقق من نشاط المستخدم ومحطته ودوره في الطلبات المحمية.
- توجد حماية محاولات تسجيل دخول متكررة.

### الفجوة
- Firebase gate هو تفعيل حساب مستخدم في مشروع المحطة، وليس بروتوكولاً كاملاً لتوثيق ملكية Station UUID واستعادة نسخة مشفرة على جهاز جديد.
- جلسة مدير الخادم تعتمد stationId رقمي في قاعدة الخادم، ولا تثبت وحدها أن الجهاز الجديد يطلب النسخة الصحيحة من نفس محطة التشغيل.
- لا يجوز استخدام Firebase client configuration كسر أو credential لخدمة النسخ المركزية.

## 9. الخادم والعزل — النتيجة

### الموجود
- API Shelf في `server/lib/server.dart` يستخدم JWT ومصادقة دورية للمدير.
- توجد آليات ملكية/تصفية station-scoped لبعض البيانات، وحقول station_id في السجلات المالية، وسجل مزامنة station-scoped.
- توجد endpoints قديمة `POST /api/v1/backup` و`POST /api/v1/restore`، لكنها **معطلة عمداً** وتعيد 409؛ تعليق المصدر يذكر أن full-file backup/restore غير آمن لقاعدة متعددة المحطات حتى تتوفر export/import مستقلة لكل محطة.

### الفجوة
- لا توجد Cloud Backup API مخصصة ذات catalog/versions/upload verify/download/repair/restore events في router المفحوص.
- لا يوجد في المصدر المفحوص server-side station UUID registration أو central Drive folder mapping.
- لا يوجد في المصدر المفحوص تكامل Google Drive للمالك أو إدارة token/KMS مركزية.
- لا نعيد تفعيل endpoints القديمة؛ يجب إنشاء تصميم station-scoped آمن ومراجعته أولاً.

## 10. قاعدة البيانات — النتيجة

- SQLite محلية، إصدار schema الحالي 43 في `lib/data/local/database.dart`.
- migrations و`onOpen` تنفذ إصلاحات schema وتضمن `GlobalIdentity.ensure`.
- station ownership في الجداول والمراجع موجود جزئياً ومُحسّن عبر migrations، لكنه لا يعادل station UUID server-registered للنسخ السحابي.
- BackupService يقرأ `system_type` من settings، ويستخدم Diesel عند غياب القيمة في إنشاء/استعادة النسخة؛ هذا غير مقبول كقرار هوية لجهاز جديد.
- snapshot الحالية تعتمد checkpoint وإغلاق DB ثم file copy؛ يجب تحويلها إلى snapshot staged متسقة ومختبرة، مع ضمان إعادة فتح DB حتى عند الفشل.
- اختبارات `test/accounting_integration_test.dart` تشمل portable JSON backup/restore وفحوص حسابية واسعة؛ لم يظهر ضمن الاختبارات المفحوصة suite مستقلة كافية لاختبار فشل snapshot/rollback وهوية محطة جديدة/رفض cross-station.

## 11. Android والجدولة — النتيجة

- `pubspec.yaml` يتضمن connectivity_plus وsecure storage وFirebase، ولا يتضمن WorkManager أو Flutter background-task plugin مخصصاً للنسخ الاحتياطي.
- `AndroidManifest.xml` يتضمن foreground service لصندوق الاختصار العائم، وليس backup worker؛ لم يظهر فيه تعريف خدمة/receiver للنسخ الاحتياطي الدوري.
- `SyncCoordinator` يعتمد اتصال الشبكة، app resume، ومؤقت 45 ثانية لتصريف مزامنة Outbox أثناء عمل التطبيق. هذا ليس ضماناً لتشغيل backup بعد إغلاق التطبيق أو في Doze.
- يجب اختيار WorkManager/آلية Flutter مناسبة بعد قياس القيود الفعلية، مع توثيق best-effort scheduling وعدم وعد المستخدم بتوقيت background دقيق.

## 12. خلاصة البنود

| المحور | نتيجة التدقيق |
|---|---|
| BackupService المحلي | موجود؛ يحتاج اختبارات تقوية وتوسعة، لا إعادة بناء |
| UUID للسجلات | موجود للمزامنة؛ لا يكفي كـ station recovery identity |
| Station UUID ثابت وموثوق server-side | فجوة |
| Firebase activation | موجود للتفعيل؛ ليس recovery station-binding |
| مدير الخادم JWT station-scoped | موجود |
| station-scoped server data | موجود جزئياً/حسب المسار |
| Cloud backup API + catalog | غير موجود في المصدر المفحوص |
| Owner Drive + user Drive | لم يظهر تنفيذهما |
| التشفير/manifest/verified upload | لم يظهر تنفيذ Cloud له |
| Android backup scheduler | غير موجود في الاعتماديات/manifest المفحوص |
| Offline sync retry | موجود، لكنه خاص بالمزامنة وليس backup scheduling |

## 13. خريطة التنفيذ المقترحة بعد التدقيق

1. **Identity groundwork:** station UUID immutable + binding server-side للحساب والنوع، مع migration واختبارات عزل.
2. **Backup core:** SQLite consistent snapshot، manifest، hash، encryption/key envelope، staging وatomic rollback.
3. **User Drive:** OAuth consent، station folder، resumable upload، catalog/status منفصل.
4. **Central backup service:** API مصادق عليه، station folder mapping server-side، owner Drive credentials خارج APK، audit/quota.
5. **Scheduler + repair:** durable queue، WorkManager، debounce/daily integrity checks، corruption quarantine وverified replacement.
6. **New-device recovery:** authenticated station selection، newest-valid fallback، عدم استبدال DB ممتلئة بصمت، atomic restore.
7. **Acceptance/release:** اختبارات cross-station/type، offline/Doze/revoke/quota/corrupt rollback، CI على commit release.

## 14. حالة Phase 0 بعد الاستكمال

**تم تدقيق المحاور المطلوبة في المصدر الرئيسي وتوثيق الفجوات.** قبل الانتقال إلى Phase 1 يجب تثبيت قرار هوية المحطة ومصدرها server-side، ثم تحويل خريطة التنفيذ أعلاه إلى ملفات ومهاجرات واختبارات محددة. لا يوجد مبرر لبدء رفع سحابي أو إعادة تفعيل backup/restore server endpoints الحالية قبل ذلك.


## 15. أول إصلاح في الأساس المحلي — 2026-12-03

- الملف: `lib/services/backup_service.dart`
- الخلل: `createDatabaseBackup()` كانت تغلق اتصال SQLite ثم تعيده فقط داخل مسار الاستثناء؛ عند نجاح snapshot كانت ترجع والاتصال ما زال مغلقاً.
- الإصلاح: إعادة فتح قاعدة التشغيل في `finally` بعد النسخ والتحقق، وحذف النسخة المؤقتة إذا لم يكتمل التحقق. لم تتغير قاعدة البيانات الأصلية أو طريقة الاستعادة أو أي وجهة سحابية.
- Commit الإصلاح: `5ce94189e0d1f6c35c6b9a14039628f7e043eaf9`
- الاختبارات: لم تُشغّل Flutter tests أو build في هذه الدفعة؛ يلزم التحقق عبر CI/بيئة Flutter. هذا إصلاح مصدر أولي ولا يثبت وحده سلامة snapshot أثناء كل حالات WAL أو rollback.
- الخطوة التالية بعد التحقق: إضافة اختبار تكامل يثبت أن اتصال قاعدة البيانات يبقى قابلاً للاستعمال بعد إنشاء backup ناجح وبعد فشل التحقق، ثم متابعة snapshot staging/manifest.
