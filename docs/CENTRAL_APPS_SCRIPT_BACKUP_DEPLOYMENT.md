# نشر جسر النسخ المركزي — Apps Script (UID-only)

- الفرع: `feature/ai-development`
- مصدر الكود: `apps_script/Code.gs`
- النسخة المطابقة: `Code.gs`
- عميل Flutter: `lib/services/central_apps_script_backup_service.dart`

## التصميم المعتمد

- التطبيق يأخذ UID للحساب المسجل حاليًا من Firebase Authentication ويرسله في طلب النسخ.
- الجسر يستخدم UID فقط لتحديد مجلد الحساب، ولا يطلب Firebase ID Token ولا يستدعي Identity Toolkit.
- لا توجد ورقة `StationBindings` أو ربط إداري بين UID وStation UUID.
- لا يعتمد الوصول على Station UUID أو الجهاز. أي جهاز يسجل الدخول بالحساب نفسه يستخدم مجلد الحساب نفسه.
- نوع المنظومة هو التقسيم المطلوب داخل مجلد الحساب: `diesel` أو `solar` أو `equivalent_hybrid`.
- الاستعادة المحلية لا تقارن Station UUID، وتستعيد نوع المنظومة الموجود داخل النسخة.
- فحوص SHA-256 والحجم وسلامة SQLite هي فحوص سلامة ملف وليست تحقق هوية.

## 1. إعداد Apps Script

1. افتح مشروع Google Apps Script الخاص بالجسر.
2. استبدل محتوى `Code.gs` بالكامل بمحتوى `apps_script/Code.gs` من الفرع أعلاه.
3. انشر Web App:
   - **Execute as:** Me.
   - **Who has access:** Anyone (بحسب الخيارات المتاحة لحساب Google).
4. استخدم عنوان `/exec` الحالي إذا أردت إبقاء عنوان التطبيق كما هو.
5. افتح GET للرابط للتأكد من ظهور رسالة أن الجسر يعمل. فحص الصحة لا ينفذ رفعًا أو استعادة.

## 2. Script Properties

الخاصية المطلوبة الوحيدة:

| الخاصية | القيمة |
|---|---|
| `CENTRAL_ROOT_FOLDER_ID` | معرّف مجلد Google Drive المركزي الذي يملكه حساب تشغيل Apps Script |

لم يعد الجسر يحتاج إلى:
- `FIREBASE_WEB_API_KEY`
- `CENTRAL_BINDINGS_SPREADSHEET_ID`
- ورقة `StationBindings`
- `ALLOWED_UIDS`

يمكن حذف الخاصيتين القديمتين من Script Properties بعد نشر النسخة الجديدة والتأكد من أن الكود المنشور هو إصدار UID-only. لا تحذف مجلد النسخ المركزي أو ملفاته القديمة.

## 3. تنظيم Drive

اسم مجلد الحساب الرئيسي يظهر باسم المحطة مع جزء قصير من UID للتعرف عليه، بينما يُحفظ UID الكامل في وصف المجلد حتى يظل الجسر قادرًا على إيجاده على كل جهاز. عند أول رفع ناجح بعد تحديث الجسر، يعيد تسمية مجلد `uid_<UID>` القديم في مكانه دون نقل أو حذف محتوياته.

التنظيم الجديد:

```
App_Central_Backups/
  <اسم المحطة> — uid_<أول 8 أحرف من UID>/
    diesel/
      base_snapshot.saqia
      archives/
        archive_<name>.saqia
    solar/
      base_snapshot.saqia
      archives/
    equivalent_hybrid/
      base_snapshot.saqia
      archives/
```

- لكل UID مجلد مستقل.
- كل نوع منظومة له مجلد مستقل داخل مجلد الحساب.
- لا يدخل Station UUID أو الجهاز في تحديد مجلد الحساب.
- الرفع الجديد يكتب في الهيكل الجديد.
- التنزيل يبحث أولًا في الهيكل الجديد، ثم يحاول العثور على الهيكل القديم `uid/<Station UUID>/<system type>` للمحافظة على النسخ الموجودة قبل التحديث.

## 4. شكل الطلبات

جميع طلبات POST تتضمن `uid` و`systemType`. لا تتضمن `idToken` أو `stationUuid`.

رفع النسخة:

```json
{
  "action": "upload",
  "uid": "FIREBASE_ACCOUNT_UID",
  "systemType": "diesel",
  "fileName": "base_snapshot.saqia",
  "fileBase64": "BASE64_ENCRYPTED_BACKUP",
  "sha256": "64_HEX_CHARACTERS"
}
```

تنزيل النسخة الأساسية:

```json
{
  "action": "download",
  "uid": "FIREBASE_ACCOUNT_UID",
  "systemType": "diesel",
  "fileName": "base_snapshot.saqia"
}
```

تنزيل أحدث أرشيف:

```json
{
  "action": "downloadLatestArchive",
  "uid": "FIREBASE_ACCOUNT_UID",
  "systemType": "diesel"
}
```

عرض الأرشيفات:

```json
{
  "action": "listArchives",
  "uid": "FIREBASE_ACCOUNT_UID",
  "systemType": "diesel"
}
```

## 5. حدود الملف وسلامته

- حد الرفع: 15 MiB.
- حد التنزيل: 20 MiB.
- يحتفظ الجسر بأحدث 10 ملفات أرشيفية.
- يتحقق من SHA-256 قبل حفظ الرفع، ويقارن الحجم المحفوظ.
- يتحقق من SHA-256 للملف عند التنزيل إذا كان الوصف يحتوي البصمة.
- يحتفظ بالنسخة القديمة حتى يكتمل إنشاء الملف الجديد والتحقق منه.
- يستخدم Script Lock لتسلسل عمليات الرفع.

## 6. التحديث في Flutter

عميل Flutter في الفرع يرسل UID الحالي من Firebase Authentication. لا يطلب ID Token ولا يحدّثه ولا يرسل Station UUID إلى الجسر. Station UUID يبقى بيانات وصفية محلية داخل حزمة النسخة فقط، وليس مفتاح الوصول إلى مجلد Drive.

عند تثبيت إصدار APK الجديد، يجب أن يكون مبنيًا من نفس الفرع الذي يحتوي تعديلات UID-only. نشر Apps Script وحده لا يحدّث كود Flutter الموجود داخل APK.

## 7. قائمة التحقق بعد النشر

1. الصق `apps_script/Code.gs` في مشروع Apps Script.
2. Deploy → Manage deployments → Edit → New version → Deploy.
3. احتفظ بعنوان Web App الحالي.
4. تأكد من وجود `CENTRAL_ROOT_FOLDER_ID` فقط كإعداد مطلوب.
5. ابنِ APK من الفرع `feature/ai-development` بعد نجاح اختبارات CI.
6. سجّل الدخول بحساب Firebase، ثم نفّذ رفعًا مركزيًا.
7. تحقق من ظهور مجلد الحساب باسم المحطة مع لاحقة UID قصيرة، وداخله مجلد نوع المنظومة.
8. سجّل الدخول بالحساب نفسه على جهاز آخر، وتحقق من تنزيل النسخة من المجلد نفسه.

