# Opening balance direction — 2026-12-10

## Change
- Added an explicit **له / عليه** direction selector to the add-beneficiary, add-worker, and add-partner forms.
- The amount field is now unsigned; the selected direction is converted to the existing signed accounting convention before saving.
- Worker opening balance is available for hybrid stations too; it is no longer hidden with the legacy single-source wage fields.
- Existing stored balances and the accounting posting logic are unchanged.

## Sign conventions preserved
- Beneficiary: positive means the beneficiary owes the station; negative means the station owes the beneficiary.
- Worker and partner: positive means the station owes the person; negative means the person owes the station.
- The helper rejects negative amounts, unsupported party kinds, and invalid direction labels. Zero remains zero.
- Carried beneficiary balance remains a separate field and is not reinterpreted by this change.

## Verification
- Added focused unit coverage for all three party kinds, both directions, zero amounts, and invalid input.
- Flutter analyze and test workflows must be checked on the final commit before building a release APK.

## Known server-side constraint
- `createBeneficiary` currently rejects non-zero opening/carried balances while a Shelf server session is active because the central accounting processor for those entries is not enabled. This change does not remove that safety guard or claim remote-session support for beneficiary opening balances. Local/offline creation continues through the existing journal posting path.
