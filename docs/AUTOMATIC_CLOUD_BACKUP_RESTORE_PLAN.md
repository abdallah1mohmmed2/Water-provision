# خطة التطوير الشاملة — النسخ الاحتياطي السحابي التلقائي والاستعادة

- المستودع: `abdallah1mohmmed2/Water-provision`
- الفرع الحالي لتطوير النسخ الاحتياطي: `feature/ai-development`
- الحالة: **الرفع الشخصي التلقائي قائم. أضيف الآن مسار النسخ المركزي UID-only إلى كود الفرع، مع مجلد حساب مشترك بين الأجهزة ومجلد فرعي لنوع المنظومة. نشر Apps Script وبناء APK واختبار الرفع الفعلي ما زالت خطوات تشغيل مطلوبة. واجهة الاستعادة المركزية على جهاز جديد ليست موصولة بعد.**
- قاعدة التشغيل: SQLite محلية وOffline-First. النسخ السحابي لا يصبح اعتماداً لتشغيل التطبيق.
- أنواع المنظومة المسموحة: `diesel` و`solar` و`equivalent_hybrid`.
- قرار المنتج المعتمد بتاريخ 9 ديسمبر 2026: حساب Firebase هو مجلد الملكية المركزي؛ UID يحدد مجلد الحساب، ونوع المنظومة يحدد المجلد الفرعي. Station UUID بيانات محلية وصفية فقط ولا يُستخدم كشرط وصول أو كشرط للاستعادة.
- الاستعادة المحلية أو المركزية لا تقارن Station UUID بالجهاز الحالي. تظل فحوص سلامة الملف وSQLite ووجود نوع منظومة صالح قائمة.


## قرار التصميم الحالي — 9 ديسمبر 2026 (يتقدم على أي وصف قديم أدناه)

1. كل حساب Firebase له مجلد مستقل: `App_Central_Backups/uid_<UID>/`.
2. داخل مجلد الحساب توجد مجلدات الأنواع: `diesel` و`solar` و`equivalent_hybrid`.
3. أي جهاز يسجل الدخول بالحساب نفسه يستخدم مجلد UID نفسه؛ لا نربط النسخ بجهاز ولا نطلب StationBindings.
4. طلبات الجسر ترسل UID فقط كمعرّف مجلد، ولا ترسل Firebase ID Token ولا تستخدم `FIREBASE_WEB_API_KEY` أو `CENTRAL_BINDINGS_SPREADSHEET_ID`.
5. لا تستخدم Station UUID للتحقق من صلاحية الاستعادة. يمكن الاحتفاظ به كبيانات وصفية داخل النسخة، لكنه لا يمنع الاستعادة على جهاز آخر.
6. الاستعادة المحلية تستعيد قاعدة النسخة ونوع منظومتها دون مقارنة بهوية الجهاز أو نوعه الحالي. تبقى فحوص سلامة SQLite والعلاقات وبنية الملف.
7. لا تُعدّل النسخة الشخصية على Google Drive ضمن هذا القرار؛ التغيير يخص الجسر المركزي ومسارات استعادة SQLite/JSON.

## 1. الهدف والنتيجة المطلوبة

تطوير خدمة نسخ تلقائي تحمي بيانات كل محطة إلى وجهتين مستقلتين:

1. **Google Drive الخاص بالمستخدم:** نسخة في حساب Google الذي يختاره المستخدم ويوافق على ربطه.
2. **Google Drive المركزي الخاص بمالك المنظومة:** نسخة مركزية، داخل مجلد مستقل لكل مستخدم/محطة، لا يستطيع المستخدم الوصول إلى بيانات محطات أخرى.

وعند تثبيت التطبيق على جهاز جديد:
- يتعرف المستخدم/المدير على المحطة نفسها ويثبت هويتها من خلال تسجيل الدخول/التحقق.
- يتحقق النظام من نوع المنظومة الثابت لهذه المحطة.
- إذا كان الجهاز جديداً وقاعدة التشغيل غير موجودة أو فارغة، يسترجع تلقائياً أحدث نسخة صالحة من المصدر المتاح، ويفحصها، ويثبتها ذرياً.
- إذا وجدت قاعدة محلية بها بيانات، **لا يستبدلها تلقائياً**؛ يوقف الاستعادة التدميرية ويعرض مقارنة/خياراً واضحاً وحماية rollback.
- لا استعادة من محطة أخرى أو من نوع منظومة مختلف حتى لو كان الملف سليماً.

## 2. مبادئ ثابتة (غير قابلة للتفاوض)

1. SQLite المحلية هي المصدر التشغيلي؛ التطبيق يعمل offline بالكامل.
2. النسخ الاحتياطي عملية حماية غير متزامنة، لا تمنع إدخال السقايات أو القبوضات أو المصروفات.
3. لكل محطة معرف ثابت `station_id`/station UUID لا يعتمد على اسم المحطة أو رقم هاتف الجهاز.
4. نوع المنظومة immutable: `diesel` أو `solar` أو `equivalent_hybrid`. لا يغيره النسخ، لا يفرضه ملف backup، ولا يسمح restore بتغيير النوع.
5. **رفض النوع/الهوية mismatch حماية إلزامية وليست خطأ يجب إصلاحه بتجاوزها.**
6. لا دمج ولا مزج بيانات محطات أو أنواع. محطة النوع الثالث مستقلة، ومصادر تشغيلها (شمسي/ديزل) داخل بياناتها فقط.
7. النسخ المعتمد لا يستبدل إلا بعد اكتمال النسخة الجديدة والتحقق منها. لا حذف آخر نسخة سليمة قبل اعتماد بديل.
8. النسخ والرفع والاستعادة idempotent: إعادة نفس العملية لا تنشئ ازدواجاً ولا تفسد الحالة.
9. لا تخزن OAuth refresh tokens أو Google credentials أو مفاتيح KMS في التطبيق أو Git أو logs.
10. لا تستخدم بيانات المحاسبة أو الأرصدة الواردة من ملف backup كقيم موثوقة مستقلة؛ الملف هو snapshot قاعدة المحطة، ويجب التحقق من سلامته ومصدره وهوويته.

## 3. الموجود الآن — لا يعاد تنفيذه

`lib/services/backup_service.dart` يحتوي بالفعل على:
- إنشاء نسخة SQLite محلية.
- تثبيت WAL/checkpoint قبل النسخ وإغلاق قاعدة البيانات أثناء النسخ.
- التحقق من SQLite header والجداول الأساسية.
- `PRAGMA integrity_check` و`PRAGMA foreign_key_check`.
- التحقق من نوع المنظومة ورفض النوع المخالف.
- حفظ نسخة عبر File Picker ومشاركة الملف.
- استعادة نسخة يختارها المستخدم مع rollback point ومحاولة rollback عند الفشل.
- JSON portable backup.

هذه القدرات المحلية تحتاج مراجعة وتوسعة/اختبارات قبل دمجها في نظام Cloud. لا تعِد كتابتها بلا فحص. ولا يعني وجودها أن Google Drive upload، المراقبة، الإصلاح، أو الاستعادة التلقائية على جهاز جديد موجودة.

## 3.1 حالة التنفيذ الحالية وقاعدة النسخ التلقائي (4 ديسمبر 2026)

**ما هو موجود في الشيفرة الآن:**
- النسخ الشخصي اليدوي إلى Google Drive، باسم ملف عربي وبصيغة مشفرة `.saqia`, مع OAuth محدود `drive.file`.
- استعادة النسخ الشخصية وفحص هوية المحطة ونوع المنظومة ضمن تدفق الاستعادة المحمي.
- عند إتمام معاملة SQLite تحمل تغييرات أعمال فعلية، يسجل التطبيق `backup_dirty_since_utc` داخل المعاملة نفسها. لا تُنشأ العلامة لعمليات القراءة أو التغييرات الصامتة أو سجلات المزامنة/النسخ وحدها.
- يحتفظ التطبيق بأول وقت تغيير غير منسوخ، ولا يعيد ضبطه مع كل تعديل؛ لذلك كثرة العمليات لا تؤجل النسخة بلا نهاية.
- `AutomaticBackupPolicy` يحدد الاستحقاق بعد مرور 3 ساعات من أول تعديل غير منسوخ، ويمنع النسخ عند عدم وجود علامة تغيّر. توجد اختبارات لهذه الحالات.

**الإكمال الحالي للرفع الشخصي التلقائي:**
- \`lib/services/automatic_drive_backup.dart\` يسجل مهمة Android WorkManager دورية كل 3 ساعات، مع شرط اتصال الإنترنت. يضيف فحصًا فوريًا عند تفعيل الميزة.
- التفعيل يتطلب اختيار المستخدم لحساب Google ومنح \`drive.file\`، وتعيين كلمة مرور النسخة؛ تحفظ كلمة المرور في \`flutter_secure_storage\` على الجهاز فقط، ولا تحفظ في SQLite أو ترفع إلى Drive. يجب على المستخدم الاحتفاظ بها لاستعادة النسخة على جهاز آخر.
- عامل الخلفية يقرأ \`backup_dirty_since_utc\`، ولا يرفع عند عدم وجود تغيير أو قبل مرور 3 ساعات. عند انقطاع الشبكة تبقى علامة التغيير في SQLite وتؤجل WorkManager المهمة حتى يتوفر الاتصال؛ وتُعاد محاولة فشل النقل وفق سياسة WorkManager.
- بعد نجاح الرفع، يحذف العامل العلامة فقط إذا بقيت مطابقة لوقت التغيير الذي التقطه قبل النسخ؛ أي تعديل جديد أثناء الرفع يبقى في الطابور.
- تعرض شاشة النسخ حالة التفعيل وآخر نجاح أو سبب الحاجة إلى إعادة ربط Drive.

**حدود التشغيل:** Android WorkManager يضمن جدولة دائمة بعد إعادة تشغيل التطبيق/الجهاز لكنه best-effort؛ قد يؤخر Doze أو قيود الشركة المصنعة التنفيذ عن الموعد الدقيق. لا يمكن للنسخ التلقائي تجاوز انتهاء موافقة Google أو الحاجة إلى تفاعل المستخدم؛ تظهر الحالة ويجب إعادة ربط Drive من داخل التطبيق.

**ما لم يكتمل بعد:**
- كود الرفع المركزي عبر Apps Script أصبح موجودًا على فرع التطوير ويستخدم UID فقط، لكن لم يتم نشر نسخة Apps Script الجديدة أو اختبارها على Drive بعد.
- واجهة استعادة النسخة المركزية على جهاز جديد، والتحقق السحابي المستقل من سلامة الملف بعد الرفع، ما زالت مراحل لاحقة.

**قاعدة المنتج المعتمدة:** لا رفع بلا تعديل؛ بعد أول تعديل غير منسوخ تُسجل مهمة مؤجلة 3 ساعات. يبقى الاستحقاق محفوظًا عند انقطاع الإنترنت أو إغلاق التطبيق، ويُصفّر فقط بعد تأكيد رفع نسخة صحيحة. وإذا طرأ تعديل أثناء إنشاء/رفع النسخة، فلا يمسح نجاح النسخة علامة التعديل الأحدث. WorkManager قد يؤخر التنفيذ بسبب قيود النظام.

## 4. البنية المقترحة

```
SQLite المحلية (Offline-first)
       |
       | Snapshot متسقة + manifest
       v
Backup Orchestrator داخل التطبيق
  - debounce بعد تغييرات مهمة
  - schedule/retry
  - integrity validation
  - تشفير package
  - queue + per-destination status
       |
       +----> Google Drive المستخدم (OAuth user consent; station folder)
       |
       +----> HTTPS Backup API (مصادقة محطة/مستخدم + تحقق + idempotency)
                    |
                    +----> Google Drive المركزي (OAuth token للمالك محفوظ backend فقط)
                    +----> سجل backup metadata/status/retention
                    +----> فحص integrity ومراقبة النسخ وإدارة repair requests
```

**Google Drive المركزي لا يدار من APK بمفتاح مالك أو service credential.** Backend هو الوسيط، يثبت association بين الحساب والمحطة، وينشئ/يختار مجلد المحطة من mapping موثوق server-side. يمنع العميل إرسال folder ID مركزي يختاره أو يبدله بحرية.

## 5. الوجهتان ومجلدات التخزين

### A. Drive المستخدم

- OAuth consent واضح على جهاز المستخدم.
- أقل صلاحيات Drive الممكنة، ويفضل scope محدود مثل `drive.file` إذا أثبتت الاختبارات أنه يحقق مجلد التطبيق/النسخ.
- مجلد التطبيق: `منظومة السقيا/نسخ احتياطية/<Station UUID>/`.
- كل محطة folder مستقل، ولا يعتمد الاسم وحده لتحديد هوية المحطة.
- يحتفظ التطبيق بمعرف Drive folder/file IDs (لا يعتمد على المسارات النصية التي يمكن إعادة تسميتها).
- إذا تغير حساب Google أو سحب المستخدم الموافقة، يظل التطبيق يعمل محلياً ويظهر أن وجهة المستخدم غير متصلة؛ لا يوقف بقية النظام.

### B. Drive المركزي للمالك

- OAuth owner consent يتم مرة عند إعداد خدمة backend، ويخزن refresh token مشفراً ومقيد الوصول.
- لا توضع token أو service account key أو KMS secret داخل APK أو repository.
- Backend ينشئ folder لكل station UUID، مع metadata تربط folder بالمستخدم والمحطة والنوع الثابت.
- Naming مقترح: `<station_uuid>_<label-sanitized>`; الاسم للعرض فقط، UUID هو المفتاح.
- لا يسمح API بتغيير station mapping بواسطة client request.
- Audit logs لكل upload/restore/delete/retention، من دون تسجيل tokens أو مفاتيح أو بيانات مالية مفصلة.

**ملاحظة قابلية التنفيذ:** حساب Google شخصي لا يملك Shared Drives بالضرورة؛ لذلك المجلد المركزي سيكون في Drive حساب المالك مع OAuth backend، أو في Shared Drive إذا كان حساب Workspace/المؤسسة مؤهلاً. نتحقق من نموذج OAuth وDrive API الحالي قبل كتابة الكود.

## 6. Snapshot وManifest

يجب إنشاء snapshot متسقة من SQLite وليس نسخ الملف أثناء كتابة عشوائية.

### Snapshot sequence
1. التقاط قاعدة البيانات من خلال SQLite backup mechanism المفضل (SQLite backup API/نسخ متسق)؛ checkpoint/WAL بطريقة آمنة، مع عدم إغلاق التطبيق أو تعطيل عمليات المستخدم لفترة طويلة.
2. إن كانت آلية النسخ الحالية تغلق قاعدة البيانات، نراجعها ونختار أقل توقف ممكن؛ لا نسخ raw DB أثناء WAL غير محسوم.
3. إنشاء ملف snapshot مؤقت؛ عدم لمس DB التشغيلية الأصلية.
4. فحص SQLite header والجداول المطلوبة/schema version.
5. تشغيل `integrity_check` و`foreign_key_check` وفحوص domain consistency الأساسية.
6. قراءة identity/type من مصدر محطة موثوق؛ رفض القيم غير الصالحة.
7. حساب hash للsnapshot، وتشفيرها، ثم حساب hash للحزمة المشفرة.
8. لا تسجل snapshot كـ `verified` إلا بعد upload ثم إعادة التحقق من النسخة التي نزلت/الموجودة في cloud.

### Manifest (بيانات تعريف النسخة)
- backup_id UUID ثابت.
- station UUID + station account/owner identity (مع أقل بيانات شخصية).
- immutable system type.
- created_at UTC + local timezone offset للتشخيص.
- sequence number (متزايد server-side أو station-bound).
- schema/database version + app version/build.
- source device ID (معرف تطبيق/جهاز غير حساس، لا Android serial).
- snapshot size + plaintext SHA-256 + encrypted-package SHA-256.
- encryption format/version, nonce, wrapped key reference.
- backup reason: startup recovery / data-change / periodic / repair / manual.
- validation results + status + uploader/destination status.
- manifest signed أو authenticated server-side، ولا يعتمد server على fields غير موثوقة من العميل.

## 7. التشفير وإدارة مفتاح الاستعادة

النسخ في Google Drive المستخدم والمركزي يجب ألا تكون SQLite plaintext.

- AES-256-GCM (authenticated encryption) للحزمة؛ nonce فريد لكل encryption.
- توليد Data Encryption Key (DEK) لكل backup أو لكل محطة حسب تصميم النسخة/التدوير.
- Envelope encryption: DEK wrapped بواسطة KMS/key service server-side؛ النسخة تحمل wrapped DEK فقط.
- Key escrow مرتبط بـ station UUID + account identity + immutable type؛ لا يمكن استرجاع/unwrap key لمحطة مختلفة.
- الجهاز الجديد يتطلب المصادقة وتأكيد station identity، ثم يطلب مفتاح النسخة عبر backend policy.
- KMS key rotation مع versioned key IDs؛ النسخ القديمة تبقى قابلة للفتح خلال migration.
- لا تضع recovery key خاماً في Drive أو DB أو log.
- threat model، مراجعة security، وتحديد مسؤولية حماية مفتاح KMS قبل production.
- خيار recovery passphrase مستقل كمسار بديل يمكن بحثه، لكنه ليس شرطاً للنسخة الأولى إذا كان key escrow محمياً وموافقاً عليه.

## 8. متى تنشأ النسخة؟

مزيج event-driven + periodic + startup/resume:

1. **بعد تغييرات بيانات مهمة:** mark dirty من repository/business transaction، وليس مراقبة UI فقط. debounce مقترح 5–15 دقيقة من آخر تغيير حتى لا يرفع عشرات النسخ خلال جلسة إدخال.
2. **نسخة يومية:** هدف مرة يومياً على الأقل إذا تغيّرت البيانات، مع اختيار نافذة هادئة.
3. **فحص دوري:** كل 3 ساعات تقريباً أثناء اليوم (schedule best-effort على Android؛ WorkManager لا يضمن توقيتاً دقيقاً).
4. **عند فتح التطبيق/عودة الاتصال:** فحص حالة النسخ، استكمال pending upload، repair queue.
5. **بعد restore:** إنشاء recovery snapshot من الحالة المستعادة، وتسجيل restore event، ثم مزامنة النسخ destinations حسب السياسة.
6. **Manual backup:** زر «نسخ الآن» يبقى كخيار، لكنه لا يكون واجباً على المستخدم.

### حدود التوقيت
Android background scheduling قد يؤجل العمل بسبب البطارية، Doze، قيود OEM، أو إيقاف التطبيق. لا نعد بوقت exact. Target repair: خلال ساعات/نفس اليوم عند الجهاز يعمل، قاعدة سليمة، اتصال موجود، ومسموح background execution. عند غياب الإنترنت، المهمة تبقى محلياً queued وتنفذ عند العودة.

## 9. سياسة كشف التلف واستبداله في نفس اليوم

كل نسخة لها lifecycle/status منفصل:
`created → snapshot_validated → encrypted → uploading → uploaded → cloud_verified → active`
وأي فشل:
`failed / corrupt / quarantined / repair_pending`.

### الكشف
- بعد كل upload: download/verify metadata, size, hashes, decrypt/authentication, SQLite integrity checks.
- فحص دوري cloud objects: hash، وجود الملف، metadata/manifest، decrypt validation، schema/SQLite checks على نسخة test temp، station/type match.
- فحص download/restore: لا تعتمد على cloud status وحده؛ يعاد التحقق عند الاستعادة.
- النسخة التالفة لا تكون restore candidate؛ تظل quarantined مع السبب.

### إصلاح
1. Mark corrupt/quarantine فور اكتشافها، وإزالة صلاحيتها من latest-valid pointer.
2. استرجاع آخر نسخة صالحة لتظل متاحة، إن وجدت.
3. إن كان الجهاز متصلاً ويملك DB سليمة، يطلب repair snapshot جديدة فوراً (بعد debounce بسيط).
4. رفع النسخة الجديدة إلى temporary object/file؛ لا overwrites لنسخة سليمة.
5. تحقق hash، decrypt/authentication، SQLite integrity/schema/foreign keys، identity/type.
6. commit/finalize الجديدة ورفع latest-valid pointer atomically.
7. تحقق أن backup جديدة فعلاً أصبحت active على كل destination المطلوبة، ثم cleanup حسب retention.
8. Retry exponential backoff + jitter؛ الحد الأعلى المقترح 6 ساعات، مع retry فوري عند app resume/network restore.
9. إذا تعذر الوصول إلى الجهاز/لا DB سليمة/لا إنترنت، لا يمكن إعادة توليد backup من Cloud server وحده؛ نستخدم fallback آخر نسخة صالحة ونوضح الحالة. **وعد الاستبدال في نفس اليوم مشروط بوجود مصدر سليمة واتصال وقدرة background.**

### مراقبة يومية
- Dashboard/status داخلي: last snapshot, last cloud verified, last healthy backup, per destination, corruption, repair attempts, queue age.
- تنبيه إداري/للمستخدم إذا مضت 24 ساعة دون نسخة سليمة، أو repair stuck، أو Drive quota/auth revoked.
- لا تعتبر copy success أن backup verified.

## 10. Retry وOffline queue

Local durable queue محفوظة في DB أو ملف queue محمي:
- backup job ID + snapshot ID.
- destinations (user Drive, central Drive) مستقلة.
- attempt count/next retry/error code (لا secrets).
- upload progress/resumable session ID.
- حالة per destination؛ نجاح user Drive لا يعني central success والعكس.
- idempotency key = backup_id + destination + upload phase.
- retries exponential backoff + jitter، وتوقف retries لأخطاء auth/quota مع حالة تتطلب إعادة موافقة/مساحة.
- network return trigger + app resume trigger + periodic worker.
- uploads resumable لملفات كبيرة، مع cleanup للـ partial uploads.

## 11. الاستعادة التلقائية على جهاز جديد

### New-device flow
1. Install/start → local DB absent or empty → Recovery flow (لا تتجاوز identity setup).
2. Sign in / station-owner verification; authenticate same station. Recover station UUID from trusted account/backend registration, not by trusting selected backup.
3. Display immutable station type read from trusted registration; confirm no cross-station/type recovery.
4. Query backup catalogs from user Drive and central service; rank by sequence and verified status, not filename/time alone.
5. Download candidates newest-first; decrypt via authorized key; validate manifest/signature/hash/schema/SQLite integrity/FK/domain consistency/identity/type.
6. If newest fails, quarantine it and automatically try next valid candidate. This fallback must not silently change station/type.
7. Create restore rollback snapshot (if any local DB), stage file in app-private temp.
8. Close DB safely, remove stale WAL/SHM for staged replacement, atomic swap/rename where supported, open DB, revalidate.
9. If validation fails after swap, restore rollback snapshot and leave app in recovery mode.
10. After success, mark restore record, create a post-restore local snapshot, schedule backup to both destinations.
11. Launch application only after required DB identity/type verification passes.

### No silent destructive restore
- Empty/new device: auto restore can proceed after identity authentication.
- Existing populated DB: never auto-overwrite. Show candidate timestamp/type/identity and require explicit confirmation with rollback guarantee.
- Station/type mismatch: hard reject and log safe audit event; no override button.

## 12. Retention and versioning (initial policy recommendation)

Versioned immutable backups; no in-place overwriting:
- 7 daily snapshots.
- 4 weekly snapshots.
- 12 monthly snapshots.
- Keep at least 2 latest verified versions regardless of tier.
- A corruption quarantine period (suggest 7 days) before permanent deletion, subject to storage budget.
- Cleanup only after confirming newer valid backups at destination(s); avoid deleting the last valid copy.
- Apply retention separately per station and per destination.
- Central owner storage may use lower-cost archive tiers later, but restore latency must be considered.

Retention is a proposal to confirm during implementation; cloud provider costs and Drive quota need measurement.

## 13. Cloud catalog and suggested data model

Backend DB tables/entities (names are proposals; inspect current schema first):
- `cloud_backup_stations`: station UUID, account/user association, immutable type, folder mappings, registration status.
- `cloud_backup_objects`: backup ID, station ID, type, sequence, schema/app versions, manifest, hashes, created time, validation status, encryption key ref, active/latest-valid flags.
- `cloud_backup_destinations`: backup ID, destination, cloud file ID, upload/verify state, retry state.
- `cloud_backup_jobs`: job ID, kind, status, attempts, next retry, last error code, created/updated.
- `cloud_backup_audit`: authenticated operation, station ID, backup ID, timestamp, result; redact sensitive data.

Do not introduce schema until implementation branch has inspected existing DB/server, and write migrations/tests first.

## 14. API proposal (not final contracts)

Use HTTPS, station/account authentication, station-bound authorization; exact paths/contracts determined after reviewing existing server routing/auth and isolation.

- `POST /api/v1/backups/init`: register/create backup metadata; server confirms station/type and allocates backup ID/sequence.
- `PUT /api/v1/backups/{backupId}/upload`: resumable upload of encrypted payload.
- `POST /api/v1/backups/{backupId}/verify`: verify uploaded content/manifest and finalize status.
- `GET /api/v1/backups/catalog`: list station's verified candidates only (including status fallback).
- `GET /api/v1/backups/{backupId}/download`: authenticated download.
- `POST /api/v1/backups/{backupId}/repair`: request repair/re-upload for damaged copy.
- `POST /api/v1/backups/{backupId}/restore-event`: audit restore (do not expose data to other stations).
- `GET /api/v1/backups/status`: per destination and last-healthy statuses.

Every route must enforce:
- identity from authenticated claims/server registration, never client-selected station.
- immutable type check.
- station ownership and per-destination access.
- idempotency, quotas, rate limiting, and file size limits.
- TLS; security logs; request validation; no secret logging.

## 15. Cost control and performance

- Snapshot creation/upload only when data changed (dirty flag/hash policy; avoid expensive full DB hash on every UI operation).
- Debounce event-based backups; deduplicate same content via hash only within same station and encrypted key context.
- Compress before encrypting (SQLite compression optional; measure CPU/storage).
- Resumable upload; limit concurrent uploads to one per station/device.
- No cloud polling while offline; backoff.
- Retention controls and quota monitoring for both Drive destinations.
- Keep central backup API/database metadata lightweight; large payloads may stream to Drive rather than stored permanently on server.
- Do not send every DB mutation to cloud; upload snapshots on policy schedule.

## 16. Privacy, security, and account changes

- OAuth consent and revoke flow for user Drive.
- Central account token server-side encrypted, least privilege, rotate/revoke documented.
- Authentication session expiration/revocation.
- Encrypted backups and station-bound wrapped key.
- Strict authorization and station isolation in server/API and folder mapping.
- Audit logging with privacy-safe identifiers; no backup payloads, keys, tokens, full financial statements in logs.
- Account changes: changing Google account affects user Drive destination only; central station association stays bound unless a secure ownership-transfer workflow is approved.
- If station ownership transfer is later required, explicit audited workflow and recovery/key policy; never reassign by editing folder name.
- Device lost/revoked: revoke its credentials, but do not delete station backup or key recovery ability automatically.

## 17. Implementation phases and gates

### Phase 0 — Audit (no feature code)
- Inspect BackupService, database schema/settings/system_type, station identity and activation/auth flows, cloud/API auth, isolation audit, CI, Google project/OAuth status, and existing backups.
- Inventory all local backup/restore behavior and current weaknesses.
- Confirm server owns immutable station identity/type; if not, implement identity groundwork as separate reviewed task.
- Deliver file-by-file implementation map and test matrix.

### Phase 1 — Backup core/local safety
- Consistent snapshot helper that doesn't destabilize the running DB.
- manifest and backup IDs.
- encrypted package format + versioned key envelope.
- integrity validator and temporary staging.
- unit tests for corruption, wrong type, wrong station, WAL, rollback.

### Phase 2 — Google Drive user destination
- OAuth and consent/revoke.
- station folder creation/catalog.
- resumable upload/download, per destination statuses, verify.
- offline durable queue and workers.
- Tests mock Drive API; no production OAuth rollout before security review.

### Phase 3 — Central backend/owner Drive
- API auth/authorization + immutable station binding.
- owner Drive OAuth server-only.
- per-station folder mapping and catalog.
- streamed upload/download and integrity verification.
- quotas/rate limit/audit/retry and station isolation tests.
- backend never accepts arbitrary owner folder IDs from client.

### Phase 4 — Automatic scheduler and same-day repair
- WorkManager/background task integration (use supported Flutter background scheduler after checking Android constraints).
- dirty/debounce, daily schedule, periodic health checks, app resume.
- repair state machine, retries, per destination, alert.
- tests for online/offline/reconnect/quota/auth revocation/corrupt copy/repair queue.

### Phase 5 — New-device automatic recovery
- secure station/account identification.
- catalog query across approved sources.
- newest-first validation and fallback.
- stage, atomic restore, rollback, post-restore backup.
- populated device conflict UI; no silent overwrite.
- tests identity/type mismatch, latest corrupt/older valid, both sources, no source, local conflict, rollback failure.

### Phase 6 — Retention, monitoring, release
- retention job and last-valid safeguards.
- monitoring/status UI and recovery explanation.
- storage/quota/cost review.
- final security review, Android device test (Doze/background, permission/revoke, low storage), release artifact, CI gates, rollout/rollback plan.

## 18. Test/acceptance matrix

Required before release (unit + integration + CI; Android device tests for background behavior):

### Identity/type and isolation
- Diesel station backup restores only diesel for same station.
- Solar station backup restores only solar for same station.
- Hybrid station backup restores only hybrid station and preserves hybrid source history.
- Same-type but different station is rejected.
- Different-type same account is rejected.
- station/type cannot be overwritten from manifest.
- backend station folder mapping is server-authenticated.
- multi-station tests prove no list/download/delete/restore cross access.

### Snapshot/cryptography/integrity
- snapshot while DB/WAL active is consistent; operations continue.
- empty/partial/truncated file, hash mismatch, altered manifest, bad GCM tag, wrong wrapped key, schema too new/old, missing required tables, SQLite/FK failure reject.
- verify uploaded object bytes equal expected package.
- encrypted backup has no readable SQLite plaintext.
- KMS/key rotation and recovery tested.

### Scheduler/replacement
- change data triggers one backup after debounce.
- no-change schedule does not create unnecessary copies.
- app killed, device restart, offline, reconnect, Doze and OEM restrictions tests.
- corrupted cloud object is quarantined and excluded from restore.
- same-day repair creates new verified version; old version remains until verified replacement.
- user Drive repair succeeds while central Drive fails and vice versa; statuses independent.
- retry idempotency and backoff; permanent auth/quota error is surfaced.
- no local DB or network: no falsely successful replacement claim.

### Restore
- new empty device auto-recovery after station identity authentication.
- newest candidate corrupt → fallback older valid.
- wrong station/type rejected even if newest.
- populated local DB is never silently overwritten.
- atomic restore/rollback if validation or app startup fails.
- after restore, app offline works; no cloud dependency.
- post-restore backup job created without duplicating financial data.

### Operational acceptance
- Flutter analyze/tests, server analyze/tests, API integration tests, release APK CI.
- Google Drive OAuth security review and consent/revoke testing.
- Android background execution tests on real devices.
- documented costs/quotas and recovery runbook.
- **No release until required checks have actual successful CI results and artifact verified.**

## 19. Failure scenarios and expected behavior

| Failure | Expected behavior |
|---|---|
| Internet unavailable | App fully operates locally; backup job queued; no blocking/error modal during business entry |
| User Drive auth revoked | User destination paused; central destination may continue; clear status and re-consent path |
| Central Drive/API unavailable | User Drive destination may continue; central retry queue |
| Storage full | Stop snapshot/upload safely; keep existing valid versions; warn, no DB data loss |
| Newest backup corrupt | quarantine; try next verified candidate |
| Station mismatch | hard reject, never merge or switch identity |
| System type mismatch | hard reject; immutable type stays unchanged |
| Existing local data on new install | no silent overwrite; safe conflict workflow |
| Upload partially interrupted | resumable or restart idempotently; partial not cataloged as valid |
| Repair cannot run same day | keep repair pending; use last valid fallback; notify that repair awaits device/network |

## 20. Definition of Done

- Both Drive destinations implemented with independent states and folder isolation.
- Snapshot integrity, encryption, manifest, station/type binding, key recovery all reviewed.
- Auto backup and periodic integrity monitor are reliable under Android scheduling constraints.
- Same-day corruption repair implemented and measured; conditions/limitations are visible.
- New-device restore auto-discovery, authentication, newest-valid fallback, atomic installation, rollback tested.
- No cross station/type restoration or merging.
- Offline operations verified after restore and with cloud disconnected.
- Retention never deletes the only valid copy.
- Security/privacy, costs, and runbook documented.
- All CI workflows pass on the exact release commit and APK artifact verified.
- This plan document updated with implementation progress and links to code/tests/CI; separate implementation ledger entries created for each phase.

## 21. Approved implementation order and decision log

### قرار التنفيذ المعتمد — 2026-12-03

- يبدأ التنفيذ بوجهة **Google Drive الشخصية للمستخدم**، ثم تضاف الوجهة المركزية بعد ثبات الرفع والاستعادة الشخصية.
- نبني من البداية عقداً موحداً متعدد الوجهات (Destination interface + حالة مستقلة لكل وجهة)، بحيث تكون الوجهة المركزية إضافة لا إعادة كتابة.
- لا نطلق الوجهتين معاً في أول مرحلة؛ ذلك يضاعف متغيرات OAuth والصلاحيات والفشل ويصعب تحديد مصدر الخلل.
- المرشح الأول للخادم المركزي هو **Google Apps Script** بدلاً من اعتماد Cloud Run مسبقاً. لم يُحسم نشره بعد؛ يمر باختبار حدود التنفيذ والحصص، حجم النسخ ورفع الملفات، المصادقة، وعزل المحطات. إذا فشل في المتطلبات، نقارن ببديل قبل أي نشر.
- لا يتطلب رفع النسخة الشخصية خادماً مركزياً في مرحلته الأولى؛ الخادم مطلوب لاحقاً لإدارة وجهة المالك المركزية وربط المحطة والتحقق من الصلاحيات ومفتاح الاستعادة وفق التصميم الأمني.

### ترتيب التنفيذ

**تدقيق Phase 0 (مكتمل كمراجعة مصدر موثقة، وليس اختبار تشغيل) → أساس الهوية واللقطة المحلية الآمنة → Google Drive المستخدم → اختبار أجهزة وOAuth → خدمة مركزية Apps Script (بعد التحقق) → الجدولة والإصلاح → الاستعادة التلقائية → الاحتفاظ والمراقبة → الإطلاق.**

### بوابة البداية التالية

قبل كتابة كود Drive، نراجع ونختبر أساس `BackupService` الحالي ونحدد الملفات/الاختبارات المطلوبة لإضافة: snapshot آمنة دون إرباك قاعدة SQLite العاملة، manifest ثابت، ربط backup بهوية المحطة والنوع، وحزمة قابلة للتحقق. لا نكرر وظائف النسخ المحلية الموجودة ولا نضع OAuth أو أسراراً في التطبيق أو المستودع.

### سجل التنفيذ

- **Phase 0:** تمت مراجعة المصدر وتوثيق الهوية والمصادقة والخادم وقاعدة البيانات وجدولة Android في `docs/PHASE_0_BACKUP_RESTORE_AUDIT.md`، commit `46c0a0c0b6d48104dbcb11074ba3d48cfc85ba5b`. لم تُنفذ اختبارات تشغيلية أو مراجعة إعدادات Google Cloud/النشر بعد.
- **المرحلة الحالية:** اعتماد التدرج الشخصي ثم المركزي، وتثبيت Apps Script كمرشح أول مشروط، وتحديد بوابة فحص أساس النسخة المحلية.
- هذا السجل لا يعني أن رفع Drive أو النسخ المركزي أو الاستعادة التلقائية قد نُفذت.


## 22. تنفيذ أساس الهوية والـ Manifest — 2026-12-03

- أضيفت خدمة `lib/services/station_backup_identity.dart` لتثبيت UUID محلي ثابت في إعداد SQLite `backup_station_uuid`.
- أصبح snapshot النسخة يحتوي جدول `backup_manifest` بهوية المحطة والنوع ووقت UTC وإصدار قاعدة البيانات ومعرّف نسخة فريد.
- التحقق من النسخة يراجع اكتمال manifest واتساق نوع المنظومة، ويقارن UUID المتوقع عند إنشاء النسخة.
- أضيف اختبار تكامل يفحص manifest وهوية المحطة داخل ملف النسخة.
- تفاصيل التنفيذ وحدوده الأمنية في `docs/BACKUP_PHASE_1_IDENTITY_MANIFEST.md`. هذا UUID محلي وليس بعدُ binding موثوقاً من الخادم؛ لم يُنفذ Drive أو OAuth أو تشفير الحزمة.

## 23. Phase 2 — Personal Google Drive backup first implementation (2026-12-03)

**Status: implementation committed; CI and real Google OAuth/Drive operation remain pending verification. This is an on-demand first slice, not automatic cloud backup completion.**

### Delivered in source
- Google sign-in 7.x uses the Web OAuth client already present in the Android Firebase config; user-facing actions request only the narrow drive.file scope.
- PersonalDriveApi uses Drive REST through the existing HTTP dependency. It creates/reuses an app-owned folder, streams a resumable upload, and queries the newest backup scoped to the current station UUID.
- A portable encrypted container is created before upload. Format v1 uses AES-256-GCM authenticated chunks (1 MiB), PBKDF2-HMAC-SHA256 (310,000 iterations), a fresh salt and nonce per chunk, and authenticated header fields for station UUID/type/total length. The passphrase must be at least 12 characters. Manual upload asks each time; auto mode stores it in device secure storage only, and users must retain it for cross-device restore.
- Backup screen provides user-triggered Drive upload, download-and-restore of the latest backup for the same station UUID, and Google authorization disconnect. Existing local snapshot/SQLite validation and rollback remain in use.
- The Drive file is an encrypted .saqia package; raw SQLite is not uploaded.

### Scope and limitations
- Manual upload/restore remains available. Automatic personal Drive backup is now implemented on the development branch with a durable SQLite dirty marker, a delayed WorkManager task, network constraints, and WorkManager retry for transport failures. It still requires explicit first-time user setup and valid Google authorization. Repair/retention, central owner Drive, Apps Script, and automatic recovery for a newly installed device are not implemented.
- Restore currently requires the current local station UUID and system type to match. New-device recovery must wait for trusted station registration/binding; do not bypass this check or accept a station UUID from an arbitrary downloaded file.
- The user must keep the backup passphrase separately. Losing it makes the encrypted file unrecoverable.
- OAuth approval, upload/download, account revocation, and restore must be exercised on the user's Android device. CI compilation/tests alone cannot prove the Google account flow works.

### Implementation files
- lib/services/personal_drive_backup_service.dart
- lib/services/backup_encryption_service.dart
- lib/features/app.dart
- pubspec.yaml
- test/personal_drive_backup_service_test.dart
- test/backup_encryption_service_test.dart



## 24. Apps Script central bridge client — implementation added (2026-12-04)

- Added `CentralAppsScriptBackupApi` targeting the deployed Apps Script endpoint configured for this station build.
- The client uploads the already-encrypted `.saqia` package as opaque bytes (Base64 JSON); it does not send plaintext SQLite or the encryption password.
- Request fields match the bridge contract: Firebase ID token, stable station UUID, immutable `systemType`, and fixed `base_snapshot.saqia` filename. Apps Script stores the object under the authenticated Firebase UID / station UUID / system type folders.
- The local database now maintains a separate `central_backup_dirty_since_utc` marker. Personal Drive success cannot acknowledge or erase the central queue. Central marker clears only after the bridge returns success and a file ID/size check, and only if no newer business mutation changed the marker.
- The existing Android WorkManager 3-hour, network-constrained backup worker attempts both destinations independently using the same encrypted snapshot. Central-only pending work can be retried after the personal marker has cleared; the backup screen displays the last successful central upload.
- Added protocol tests for request metadata/encoded payload, unsupported system type, and rejected bridge response.
- **Verification status:** GitHub Actions analyze and APK build are running against the current branch commit; do not install/release until both complete successfully. A successful CI run verifies compilation/tests only, not real Apps Script upload or restore on the user's device.
- **Remaining runtime gate:** Confirm the deployed Apps Script version is updated to the revised `Code.gs` contract (POST `action`, `stationUuid`, `systemType`, `fileBase64`), sign in to the station's Firebase account, and perform one real central upload. Base64 request size/quota limits still need measurement with the station's actual encrypted backup size. The central bridge is upload-only in this phase; central restore/new-device recovery remains a separate protected step.
