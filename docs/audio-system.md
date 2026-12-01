# نظام الصوتيات الموحد — feature/app-audio-system

## التصميم الجديد
- جميع الصوتيات أصبحت في أصل واحد: `assets/audio/irrigation_time/saqia_audio_bundle.zip` (201 MP3).
- ملف manifest: `assets/audio/saqia_audio_manifest.json` يحفظ عدد الملفات المتوقع وبصمة SHA-256 للحزمة.
- Android يستخرج الحزمة إلى cache واحد `saqia_unified_audio_v1`؛ يفحص البصمة قبل الاستخراج، ثم العدد والأسماء المطلوبة، ثم metadata/مدة كل MP3 عبر `MediaMetadataRetriever`.
- عند تلف cache أو فقد marker أو نقص/زيادة أسماء الملفات، يمسح cache ويعيد استخراج الحزمة تلقائيًا.
- مشغل MediaPlayer فعلي واحد مشترك بين الوقت وERP. الأسماء البرمجية القديمة في MainActivity هي aliases إلى نفس المشغل، وليست مشغلين منفصلين.
- وقت السقاية أعلى أولوية: لا تقاطع ERP MP3 الجاري؛ يكمل المقطع الحالي فقط، ويُلغى TTS ERP أو فاصل ما بين المقاطع عند وصول طلب وقت، ثم تستكمل ERP FIFO بعد إفراغ طابور الوقت.
- الوقت FIFO، وERP FIFO. لا يوقف ERP إعلان وقت نشط ولا يعيده من البداية. مقاطع ERP الطويلة تتسلم الطابور واحدًا تلو الآخر.
- TTS fallback للوقت يبقى عند تعذر استخراج/تشغيل MP3. ERP الأرقام غير المدعومة بالمقاطع، مثل القيم الأكبر من 999,999 واللترات الكسريّة، تستخدم TTS.

## محتويات الحزمة
- الوقت: from/to/and/am/pm، h_1..h_12، n_1..n_59.
- الأرقام: num_1..num_99، hundred_1..hundred_9، thousand_1/thousand_2/thousand_unit.
- الوحدات: riyal/liter/hour_unit/minute_unit.
- تنبيهات: conflict_owner، diesel_rem_prefix، end_before_start، expense_prefix، oil_change_alert، partner_share_required، receipt_prefix، total_duration_prefix، welcome_promo، worker_salary_required.

## خريطة أحداث ERP
| الحدث | الصوت |
|---|---|
| تعارض اسم صاحب السقاية | conflict_owner |
| الديزل السابق للطرف (ديزل فقط) | diesel_rem_prefix + رقم + liter |
| حفظ سقاية | total_duration_prefix + مدة التشغيل + الوحدات |
| نهاية قبل البداية | end_before_start |
| إعداد راتب العامل غير صالح | worker_salary_required |
| إعداد حصة الشريك غير صالح | partner_share_required |
| ترويج أول تشغيل | welcome_promo مرة واحدة |
| تنبيه الزيت warning/due | oil_change_alert، وفق interval المحلي 3 ساعات |
| قبض | receipt_prefix + رقم + riyal |
| صرف/مصروف | expense_prefix + رقم + riyal |

## قواعد لا تتغير
- الصوت اختياري ولا يؤثر على الحفظ أو العمليات المحاسبية.
- إعداد الصوت العام يحكم تشغيل الأصوات.
- المدة المنطوقة هي مدة التشغيل الفعلية، لا مدة الفوترة/الخصومات.
- لا تغيير في قواعد المحاسبة أو قاعدة البيانات أو ربط الأحداث خلال استبدال المحرك.

## التحقق
- CI يتحقق من SHA-256 للحزمة، العدد 201، وجود كل الأسماء المتوقعة، وffprobe لجميع المقاطع.
- Android cache يتأكد من فك MP3/metadata ومدة إيجابية.
- هذه الاختبارات لا تثبت وضوح النطق أو pacing؛ الاستماع على الهاتف مطلوب.
- لا نعلن اكتمال النظام إلا بعد نجاح Analyze وFlutter tests وRelease APK CI ثم اختبار صوت واقعي على الجهاز.

## ملفات
- `lib/services/irrigation_time_voice_service.dart`: تسلسل وقت السقاية.
- `lib/services/erp_alert_audio_service.dart`: تسلسل ERP، الأرقام، welcome/oil reminder.
- `lib/features/app.dart`: event mapping.
- `android/app/src/main/kotlin/com/saqia/saqia_station/MainActivity.kt`: extraction/cache validation، shared player، queue arbitration، TTS fallback.
- `.github/workflows/build-apk.yml`: integrity/ffprobe validation.

## تسليم
- الفرع الحالي فقط: `feature/app-audio-system`.
- لا merge إلى main ولا نشر release مستقل الآن.
- ملفات ZIP القديمة (time/ERP/overlay) أزيلت من assets والمستودع بعد التحويل.

## تعديل سرعة صوتين فقط — 2026-12-01
- قبض وصرف/مصروف: تسريع معتدل بمعدل 1.10x لمقاطع الإعلان وأرقام المبلغ ووحدة الريال، مع تطبيق المعدل نفسه على TTS fallback.
- إعلان إجمالي مدة السقاية: تسريع معتدل 1.10x لكل مقاطع الإعلان (البادئة والأرقام والوحدات).
- بقية أحداث ERP وأصوات وقت البداية/النهاية وإعلانات الديزل والترحيب والتنبيهات لا تتغير سرعتها (1.0x).
- السرعة مرتبطة بكل حدث ضمن طابور الصوت، للحفاظ على عزلها عند تتابع أو انتظار عدة إعلانات.
