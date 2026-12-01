# معلومات توقيع Android

## مصدر مفتاح Release الحالي

توقيع APK Release يستخدم المفتاح الأصلي المحفوظ في GitHub Repository Secrets، وليس مفتاح debug محلي/موجود بالمستودع.

Secrets المستخدمة (القيم لا تُقرأ أو تُعرض):

- `KEYSTORE_BASE64`: ملف keystore مشفر Base64.
- `STORE_PASSWORD`: كلمة مرور keystore.
- `KEY_ALIAS`: alias للمفتاح.
- `KEY_PASSWORD`: كلمة مرور المفتاح.

## آلية البناء

1. Workflow يفك `KEYSTORE_BASE64` داخل runner إلى `android/app/release-keystore.jks` (ملف مؤقت لا يُضاف للمستودع).
2. Gradle يربط Release حصريًا بإعداد `githubRelease` ويقرأ كلمات المرور وAlias من متغيرات البيئة.
3. إذا غاب أي secret أو ملف keystore، يفشل بناء Release بوضوح؛ لا يوجد fallback إلى debug signing.
4. بعد البناء، CI يتحقق أن شهادة APK تطابق شهادة keystore، ويطبع SHA-256 للشهادة العامة فقط.

**لا ترسل أو تضع قيم الأسرار في الكود أو المحادثة.**
