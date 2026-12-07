# نشر جسر النسخ المركزي — Apps Script

الملف التنفيذي: `apps_script/Code.gs`

الجسر مصمم ليتوافق مع عميل Flutter الحالي في:
`lib/services/central_apps_script_backup_service.dart`

## الوظائف المدعومة

| العملية | action | الوصف |
|---|---|---|
| رفع النسخة الأساسية | `upload` مع `base_snapshot.saqia` | يحفظ النسخة الجديدة ويتحقق من حجمها قبل نقل النسخة السابقة إلى المهملات |
| رفع نسخة أرشيفية | `upload` مع اسم يبدأ بـ `archive_` وينتهي بـ `.saqia` | يحفظ الأرشيف ويحتفظ بأحدث 10 ملفات |
| استعادة النسخة الأساسية | `download` | يعيد محتوى الملف بصيغة Base64 |
| استعادة أرشيف محدد | `download` مع اسم الأرشيف | يعيد أحدث ملف مطابق للاسم |
| استعادة أحدث أرشيف | `downloadLatestArchive` | يعيد أحدث ملف في مجلد الأرشيف |
| عرض الأرشيفات | `listArchives` | يعيد بيانات وصفية لأحدث 10 أرشيفات دون محتواها |

كل العمليات تتطلب Firebase ID Token صالحاً وربطاً إدارياً يطابق UID وUUID ونوع النظام. لا يستطيع التطبيق تسجيل محطة جديدة أو تغيير ربطها بنفسه.

## 1. إعداد مشروع Apps Script

1. افتح مشروع Google Apps Script الخاص بالنسخ المركزي.
2. استبدل محتوى `Code.gs` بالكامل بمحتوى `apps_script/Code.gs` من هذا المستودع.
3. انشره كـ Web App:
   - **Execute as:** Me (مالك المشروع).
   - **Who has access:** Anyone، إذا كان هذا الخيار متاحاً في بيئة الحساب.
4. لا تعتبر إتاحة عنوان Web App للعامة إتاحة للنسخ؛ كل طلب POST يخضع لمصادقة Firebase وربط المحطة.
5. لا ترسل Firebase ID Token في عنوان URL. الجسر لا يقبل المصادقة عبر GET؛ يستخدم GET لفحص الصحة فقط.

## 2. إعداد Script Properties

من Project Settings → Script Properties أضف الخصائص التالية:

| الخاصية | القيمة |
|---|---|
| `FIREBASE_WEB_API_KEY` | مفتاح Web API لمشروع Firebase `manzoma-ststion` |
| `CENTRAL_ROOT_FOLDER_ID` | معرّف مجلد Google Drive الجذري الذي يملكه حساب تشغيل السكربت |
| `STATION_BINDINGS_JSON` | خريطة ربط المحطات المعتمدة |

مثال بنيوي، استبدل القيم الوهمية بقيمك الفعلية:

```json
{
  "01234567-89ab-cdef-0123-456789abcdef": {
    "uid": "FIREBASE_AUTH_UID",
    "systemType": "equivalent_hybrid"
  }
}
```

- UUID هو قيمة `backup_station_uuid` الثابتة من قاعدة بيانات المحطة.
- UID هو Firebase Authentication UID للحساب المصرح له.
- نوع النظام أحد: `diesel` أو `solar` أو `equivalent_hybrid`.
- لا تضع ID Token أو كلمة مرور أو Service Account private key في هذه الخريطة.
- أضف الربط يدوياً بعد التحقق من ملكية المحطة. لا تنشئ الربط بناءً على بيانات يرسلها التطبيق.

## 3. التعامل مع مفتاح Firebase الحقيقي

المفتاح الذي ظهر في الشيفرة السابقة لا ينبغي تضمينه في ملف GitHub أو APK. النسخة الحالية تقرأه حصراً من Script Properties.

مفتاح Firebase Web API ليس بديلاً عن مصادقة المستخدم ولا يمنح صلاحيات Admin بحد ذاته، لكنه معرّف مشروع يجب حمايته من إساءة الاستخدام:
1. لا تضعه في المستودع.
2. اضبط قيود API للمفتاح بحيث يسمح فقط بـ Firebase Identity Toolkit API التي يحتاجها هذا الجسر، وتأكد أن القيود لا تمنع طلبات Apps Script.
3. إذا كان المفتاح قد نُشر في مستودع عام أو ظهرت عليه إساءة استخدام، أنشئ مفتاحاً بديلاً وحدث Script Property ثم ألغِ القديم بعد التحقق من عمل الجديد.
4. لا ترسل المفتاح أو Firebase ID Token في المحادثات أو السجلات.

## 4. تنظيم التخزين

ينشئ الجسر الهيكل التالي تلقائياً:

```
App_Central_Backups/
  uid_<Firebase UID>/
    <Station UUID>/
      <system type>/
        base_snapshot.saqia
        archives/
          archive_<unique-name>.saqia
```

تُحفظ الأنواع الثلاثة في مجلدات منفصلة. لا يقرأ المستخدم إلا مجلد المحطة والنوع اللذين يطابقان ربطه الإداري.

### ضمان سلامة الاستبدال والاحتفاظ

- ينشأ الملف الجديد أولاً.
- يقارن الجسر الحجم المحفوظ بحجم البايتات المرسلة.
- لا ينقل النسخة الأساسية القديمة إلى المهملات إلا بعد نجاح التحقق.
- يستخدم `LockService` لتسلسل عمليات الكتابة ومنع تعارض عمليات الرفع المتزامنة.
- يحتفظ بآخر 10 ملفات أرشيفية حسب وقت آخر تحديث.
- حد الملف الواحد 20 MiB. هذا حد حماية محافظ بسبب حدود Apps Script؛ لا ترفعه قبل تصميم رفع مجزأ إذا كبرت النسخ.

## 5. عقد طلبات الاستعادة والأرشيف

كل طلب POST يحتوي على `idToken` و`stationUuid` و`systemType`.

استعادة النسخة الأساسية:

```json
{
  "action": "download",
  "idToken": "FIREBASE_ID_TOKEN",
  "stationUuid": "01234567-89ab-cdef-0123-456789abcdef",
  "systemType": "diesel",
  "fileName": "base_snapshot.saqia"
}
```

استعادة أحدث أرشيف:

```json
{
  "action": "downloadLatestArchive",
  "idToken": "FIREBASE_ID_TOKEN",
  "stationUuid": "01234567-89ab-cdef-0123-456789abcdef",
  "systemType": "diesel"
}
```

عرض قائمة الأرشيفات:

```json
{
  "action": "listArchives",
  "idToken": "FIREBASE_ID_TOKEN",
  "stationUuid": "01234567-89ab-cdef-0123-456789abcdef",
  "systemType": "diesel"
}
```

استجابة التنزيل الناجحة تتضمن `fileBase64` و`sizeBytes`. يجب على عميل الاستعادة التحقق من الحجم قبل فك التشفير أو استبدال قاعدة البيانات المحلية.

## 6. النشر وتحديث عنوان التطبيق

1. احفظ Script Properties.
2. من Deploy → Manage deployments حدّث إصدار Web App الحالي أو أنشئ نشراً جديداً.
3. انسخ عنوان Web App المنتهي بـ `/exec`.
4. إذا تغير العنوان، حدث `CentralAppsScriptBackupApi.endpoint` في Flutter. إذا احتفظت بعنوان النشر الحالي فلا يلزم تغيير العميل.
5. اختبر رفع نسخة فعلية وتأكد من وجودها في Drive ومن مطابقة الحجم قبل تفعيل النسخ التلقائي للمستخدمين.

## 7. حدود التكامل الحالي مع Flutter

- عميل Flutter الحالي يرسل `action=upload` للنسخة الأساسية `base_snapshot.saqia` فقط.
- وظائف الأرشيف والتنزيل والاستعادة وقائمة الأرشيفات أصبحت متاحة في الجسر، لكنها **ليست موصولة بعد بواجهات أو خدمات Flutter**. لا تعتبر الاستعادة المركزية مفعلة داخل التطبيق حتى يضاف عميل لها وتُختبر دورة الاستعادة كاملة.
- استجابة GET هي فحص صحة فقط؛ لا تستخدمها لتنزيل نسخة أو تمرير Token.
- الجسر يتعامل مع ملف `.saqia` كبيانات معتمة ولا يفك تشفيره.
- لا يغير الجسر علامة النسخ المحلية. يظل التطبيق مسؤولاً عن اعتبار الرفع ناجحاً فقط بعد استلام `status=success` و`fileId` وحجم مطابق.

## 8. تشخيص الأخطاء

- `Unauthorized: Firebase token is invalid...`: تحقق من أن المفتاح يعود إلى مشروع `manzoma-ststion` وأن الرمز صادر من هذا المشروع ولم تنته صلاحيته.
- `Firebase user is not authorized for this station...`: تحقق من UID وUUID ونوع النظام في `STATION_BINDINGS_JSON`. لا تزل فحص الملكية لحل الخطأ.
- `Central bridge is missing ... configuration`: تحقق من Script Properties الثلاث.
- `Drive did not store the complete backup`: لا تحذف النسخة القديمة؛ راجع صلاحيات Drive والمساحة وسجل Executions.
- اختبارات Flutter الوهمية لا تثبت نجاح Apps Script أو صلاحيات Drive؛ الاختبار النهائي يجب أن يتم عبر نشر حقيقي ورفع ملف فعلي.
