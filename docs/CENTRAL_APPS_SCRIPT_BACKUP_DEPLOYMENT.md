# نشر جسر النسخ المركزي — Apps Script

الملف التنفيذي: `apps_script/Code.gs`

هذا الجسر يطابق عقد Flutter الحالي في:
`lib/services/central_apps_script_backup_service.dart`

الطلب المدعوم:
- `action=upload`
- `idToken`: Firebase ID token
- `stationUuid`: UUID ثابت للمحطة
- `systemType`: `diesel` أو `solar` أو `equivalent_hybrid`
- `fileName`: يجب أن يكون `base_snapshot.saqia`
- `fileBase64`: محتوى النسخة المشفرة فقط

الاستجابة الناجحة تعيد `status`, `fileId`, `fileName`, `sizeBytes` كما يتوقعها تطبيق Flutter.

## 1. إعداد مشروع Apps Script

1. افتح مشروع Google Apps Script المخصص لجسر النسخ المركزي، أو أنشئ مشروعاً جديداً مملوكاً لحساب مالك النسخ المركزي.
2. استبدل محتوى ملف `Code.gs` بالكامل بمحتوى `apps_script/Code.gs` من هذا المستودع.
3. من إعدادات المشروع اختر المنطقة الزمنية المناسبة؛ لا يعتمد التحقق الأمني على المنطقة الزمنية.
4. شغّل عملية النشر Web App من حساب المالك، بحيث يكون التنفيذ **Execute as: Me**.
5. اجعل الوصول **Anyone** حتى يستطيع التطبيق إرسال الطلب دون جلسة Google؛ هذا لا يجعل الرفع عاماً لأن كل طلب يمر بتحقق Firebase وربط المحطة. لا تستخدم خيار الوصول العام كبديل عن التحقق.

## 2. إعداد Script Properties

من Project Settings → Script Properties أضف:

| الخاصية | القيمة |
|---|---|
| `FIREBASE_WEB_API_KEY` | Web API key لمشروع Firebase `manzoma-ststion`، مع تفعيل Identity Toolkit API وعدم تقييده بقيود HTTP referrer التي تمنع طلبات Apps Script |
| `CENTRAL_ROOT_FOLDER_ID` | معرّف مجلد Drive الجذري الذي يملكه حساب مالك النسخ |
| `STATION_BINDINGS_JSON` | خريطة ربط المحطات المعتمدة الموضحة أدناه |

مثال بنيوي فقط — استبدل القيم بقيم حقيقية من Firebase والمحطة، ولا تنسخ القيم الوهمية:

```json
{
  "01234567-89ab-cdef-0123-456789abcdef": {
    "uid": "FIREBASE_AUTH_UID",
    "systemType": "equivalent_hybrid"
  }
}
```

- UUID هو `backup_station_uuid` الثابت المخزن في قاعدة المحطة.
- UID هو Firebase Authentication UID للحساب المصرح له بهذه المحطة.
- `systemType` هو نوع المحطة الثابت. يجب أن يطابق النوع الذي يرسله التطبيق.
- لا تضف ربطاً بناءً على طلب HTTP وارد من التطبيق. الربط يضاف إدارياً فقط بعد التحقق من ملكية المحطة.
- لا تضع Firebase service-account private key أو OAuth refresh token في Script Properties أو التطبيق. هذا الجسر لا يحتاج إلى Admin SDK secret.

## 3. النشر وتحديث عنوان التطبيق

بعد حفظ الخصائص:
1. Deploy → Manage deployments.
2. أنشئ Web app deployment جديداً أو حدّث النشر الحالي إلى إصدار جديد.
3. انسخ عنوان Web app الذي ينتهي بـ `/exec`.
4. حدّث `CentralAppsScriptBackupApi.endpoint` في Flutter إلى العنوان الجديد إذا تغيّر. إذا حدّثت إصدار النشر نفسه مع الاحتفاظ بعنوانه، فلا يلزم تغيير Flutter.
5. لا تعتبر ظهور رسالة الخدمة في GET دليلاً على نجاح الرفع؛ اختبار القبول هو رفع ملف مشفر من التطبيق والتحقق من وجوده في مجلد المحطة.

## 4. تنظيم التخزين وسلوك الاستبدال

ينشئ الجسر هذا الهيكل تلقائياً تحت المجلد الجذري:

```
<central root>/
  uid_<Firebase UID>/
    <station UUID>/
      <system type>/
        base_snapshot.saqia
```

ينشئ الملف الجديد ويتحقق من حجمه أولاً، ثم ينقل النسخة السابقة ذات الاسم نفسه إلى المهملات. إذا فشل إنشاء الملف أو فحص حجمه، لا يتخلص من النسخة السابقة. الوصول إلى مجلدات المحطات الأخرى لا يتم عبر مدخلات العميل.

حد الرفع الحالي 20 MiB للملف المشفر. إذا تجاوزت نسخة المحطة هذا الحد، يلزم تطوير رفع مجزأ/Resumable قبل رفع الحد؛ لا ترفع الحد عشوائياً لأن Apps Script له حدود لحجم الطلب والتنفيذ.

## 5. تفسير أخطاء Unauthorized

- `Firebase token is invalid, expired, or belongs to another Firebase project`: تأكد أن `FIREBASE_WEB_API_KEY` من مشروع `manzoma-ststion` وأن الحساب مسجل الدخول ولم يُعطّل.
- `Firebase user is not authorized for this station and system type`: راجع UID وUUID والنوع في `STATION_BINDINGS_JSON`. لا تعالجها بإزالة فحص الربط.
- أخطاء `Central bridge is not configured`: إحدى Script Properties مفقودة أو فارغة.
- `Central backup service error`: راجع Executions في Apps Script؛ لا تسجل أو تشارك ID Token أو محتوى النسخة.

## 6. حدود التنفيذ

- الجسر يقبل الرفع فقط؛ لا يوفر تنزيل/استعادة مركزية أو إدارة احتفاظ متقدمة.
- التحقق من Firebase يتم عبر Firebase Auth REST `accounts:lookup` باستخدام API key للمشروع؛ ثم يطابق UID مع ربط إداري ثابت.
- الملف يعامل كبيانات مشفرة opaque؛ لا يفك تشفيره ولا يطلب كلمة مرور النسخة.
- لا يغير هذا الملف علامة النسخ المحلية؛ Flutter لا يمسحها إلا بعد استجابة نجاح مع file ID وحجم مطابق.
- يلزم اختبار نشر فعلي من التطبيق قبل اعتبار الوجهة المركزية عاملة. اختبارات Flutter الوهمية لا تختبر إعدادات Google Apps Script أو Drive الفعلية.
