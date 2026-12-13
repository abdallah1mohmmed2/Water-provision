# Party entitlement start dates — 2026-12-10

## Behavior
- Worker add form shows a calendar date only when the configured pay method includes hourly and/or percentage compensation. Fixed-only workers keep the existing salary behavior and do not receive this date gate.
- A worker's hourly/percentage irrigation entitlement is posted only when the irrigation date is on or after the selected date.
- Partner add form always includes the calendar date. Direct irrigation profit accrual and periodic profit distribution include the partner only from that date.
- The selected date is stored on the party record. Existing rows keep a null date and retain their historical eligibility; no existing transaction or opening balance is rewritten.
- The date comparison is by calendar day, inclusive of the selected day.

## Database
- SQLite schema version 48 adds nullable `entitlement_start_date` to workers and partners. The idempotent open-time repair also covers restored databases missing the new columns.

## اختبار ترقية النسخة المرفوعة
- تم تحديث اختبار قاعدة البيانات المرفوعة ليتوقع الإصدار 48 بدل 47، ويتحقق صراحةً من وجود عمود `entitlement_start_date` في جدولي العمال والشركاء.

## معالجة فشل المزامنة والترقيات
- أضيف عمود `entitlement_start_date` إلى مخطط الخادم تلقائيًا للمحطات القديمة والجديدة في جدولي العمال والشركاء.
- أضيف الحقل إلى قائمة حقول البيانات الأساسية المسموح بمزامنتها إلى الخادم؛ يعالج ذلك رفض أحداث إنشاء/تحديث العامل والشريك.
- حُدّثت توقعات اختبارات الترقية من الإصدار 47/42 إلى الإصدار الحالي 48.
