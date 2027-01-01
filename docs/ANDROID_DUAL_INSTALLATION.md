# تثبيت نسختين من منظومة السقيا على Android

يعتمد هذا الإعداد مشروع Firebase واحدًا (`manzoma-ststion`) مع تطبيقَي Android مسجلين وحسابَي Firebase Authentication مستقلين.

## هويات التطبيق

| النسخة | Gradle flavor | Android applicationId | اسم الأيقونة |
|---|---|---|---|
| الأصلية | `primary` | `com.saqia.saqia_station` | منظومة |
| الثانية | `clone` | `com.saqia.saqia_station.clone` | منظومة - النسخة الثانية |

لم يتغير معرّف النسخة الأصلية؛ لذلك يبقى تحديثها فوق تثبيتها الحالي ممكنًا. اختلاف `applicationId` يجعل Android يعامل النسختين كتطبيقين مستقلين، مع قواعد SQLite وملفات التطبيق وFlutter Secure Storage وقاعدة WorkManager منفصلة لكل نسخة.

## الإعداد المطلوب مرة واحدة في Firebase Console

1. افتح مشروع Firebase الحالي `manzoma-ststion`.
2. من Project settings > Your apps أضف تطبيق Android جديدًا بالمعرّف الدقيق: `com.saqia.saqia_station.clone`.
3. نزّل ملف `google-services.json` الخاص بالتطبيق الجديد، وضعه في: `android/app/src/clone/google-services.json`.
4. لا تستبدل ملف النسخة الأصلية `android/app/google-services.json`.
5. إذا استُخدم Google Sign-In/Drive الشخصي على النسخة الثانية، أضف بصمات SHA-1 وSHA-256 لشهادة التوقيع المناسبة في إعداد تطبيق Android الجديد، ثم نزّل ملف JSON مجددًا. موفر Email/Password لا يحتاج بصمات SHA لتسجيل الدخول بالبريد وحده.
6. فعّل Email/Password في Authentication، وأنشئ مستخدمًا مستقلًا لكل نسخة من Users. سجّل النسخة الأصلية بالحساب الأول والنسخة الثانية بالحساب الثاني.

لا يمكن إنشاء ملف Firebase للنسخة الثانية يدويًا أو نسخ ملف النسخة الأولى؛ يجب أن يصدر الملف من Firebase بعد تسجيل package الجديد. لا تضع كلمات المرور أو مفاتيح حساب خدمة في المستودع.

## البناء

تجهيز إعداد Firebase للنسخة الأصلية:

```bash
flutter build apk --release --flavor primary $(python3 tooling/prepare_firebase_dart_defines.py)
```

تجهيز إعداد Firebase للنسخة الثانية بعد إضافة ملفها من Firebase Console:

```bash
flutter build apk --release --flavor clone $(SAQIA_ANDROID_FLAVOR=clone python3 tooling/prepare_firebase_dart_defines.py)
```

يمكن استخدام `--debug` بدلًا من `--release` للتجربة. ينتج Flutter ملفين باسمَي `app-primary-release.apk` و`app-clone-release.apk` في مجلد `build/app/outputs/flutter-apk/`.

من GitHub Actions افتح workflow `Build Android Release (manual after tests)`، واختر `primary` أو `clone` من مدخل Android flavor. بناء `clone` يتطلب وجود ملف Firebase الصحيح في المسار المذكور.

## فصل الحسابات والنسخ الاحتياطية

- يجب أن يسجل كل تطبيق بحساب Firebase مستقل. Firebase UID، لا البريد النصي، هو مفتاح مجلد النسخ المركزي.
- لا ننسخ قاعدة SQLite بين النسختين ولا نشارك مجلدات البيانات المحلية.
- تم تشديد عامل النسخ الخلفي: إذا تغيّر حساب Firebase بعد جدولة المهمة، يرفض العامل UID القديم ولا يرفع النسخة إلى حساب سابق.
- لا يعني اختلاف حساب Firebase أن قواعد Firestore أو أي API أخرى أصبحت معزولة تلقائيًا؛ قواعد الوصول في الخدمات السحابية تظل مسؤولة عن ذلك. هذا التطبيق يستخدم UID في جسر النسخ المركزي الحالي.

## الحالة والقيود

ملف Firebase الخاص بالنسخة الثانية غير مضمّن بعد؛ لم يُنشأ له App ID مصطنع. لذلك لا يمكن تأكيد بناء APK النسخة الثانية حتى تسجيل التطبيق وتنزيل ملف JSON. النسخة الأصلية تحتفظ بإعدادها الحالي. يلزم تشغيل Flutter analyze/tests وبناء primary، ثم بناء clone بعد إضافة ملفه، واختبار تثبيت النسختين على هاتف فعلي.
