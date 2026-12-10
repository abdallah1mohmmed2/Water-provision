# Party activity age counters — 2026-12-10

## Card behavior
- Beneficiary cards show elapsed calendar days since the last posted cash receipt only when the current beneficiary balance is positive (the beneficiary owes the station).
- Beneficiary, worker, and partner cards show elapsed calendar days since their latest non-cancelled irrigation.
- If no matching operation exists, the card displays "لا توجد عملية مسجلة".
- Days are calendar-day differences using the app clock; the current activity date displays as 0 days. Invalid or future dates are treated as unavailable.

## Data sources and safeguards
- Cash receipt date: latest positive, posted `payments` row linked to the beneficiary. Station-scoped where station ownership is known; legacy rows with a null station_id remain eligible because their beneficiary foreign key identifies the party.
- Irrigation date: latest `irrigations.date` (falling back to `start_datetime`) for the beneficiary, worker, or partner, excluding cancelled irrigations and scoped to the party's station.
- Worker/partner lookups rely on their party foreign key, including legacy records where the party_type field may not have been populated consistently.
- Read-only display fields only; no journal, balance, payment, or irrigation records are modified.

## Tests
- Added unit tests for same-day and multi-day calendar differences, missing/invalid dates, and future dates.
