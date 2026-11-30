# Audio System Rebuild — Bundle Inventory

Branch: `feature/app-audio-system`

## Uploaded unified bundle
- GitHub path: `assets/audio/irrigation_time/saqia_audio_bundle.zip`
- Local inspection: the attached ZIP was opened and its entries inspected.
- Bundle SHA-256: `e63c379718f9fd5769783b8ff14e47bb09987225821c259298c0e3268fd0504e`
- Contains 201 MP3 files (2,850,768 extracted bytes).
- No empty files or malformed initial MP3 signatures were detected in the structural check.
- Bundle has one root folder `saqia_audio_bundle/`; all MP3s are directly inside it.
- The bundle does not contain a manifest. The new implementation must add a generated/maintained manifest and validate extraction, expected filenames, and file hashes.

## Inventory
### Irrigation-time voice
- `from.mp3`, `to.mp3`, `and.mp3`, `am.mp3`, `pm.mp3`
- `h_1.mp3` through `h_12.mp3`
- `n_1.mp3` through `n_59.mp3`

### Number building blocks
- `num_1.mp3` through `num_99.mp3`
- `hundred_1.mp3` through `hundred_9.mp3`
- `thousand_1.mp3`, `thousand_2.mp3`, `thousand_unit.mp3`
- Units: `riyal.mp3`, `liter.mp3`, `hour_unit.mp3`, `minute_unit.mp3`

### Event prompts
- `conflict_owner.mp3`
- `diesel_rem_prefix.mp3`
- `end_before_start.mp3`
- `expense_prefix.mp3`
- `oil_change_alert.mp3`
- `partner_share_required.mp3`
- `receipt_prefix.mp3`
- `total_duration_prefix.mp3`
- `welcome_promo.mp3`
- `worker_salary_required.mp3`

## Existing Flutter event mapping to preserve
- Irrigation time selection: from/to + hour + optional and/minute + am/pm.
- Overlapping irrigation owner conflict: `conflict_owner`.
- Previous diesel balance: `diesel_rem_prefix + number + liter`.
- Successful irrigation save: `total_duration_prefix + duration number/unit clips`.
- End-before-start validation: `end_before_start`.
- Missing worker salary configuration: `worker_salary_required`.
- Missing partner share configuration: `partner_share_required`.
- First-install welcome: `welcome_promo`, once-only marker.
- Oil service warning/due reminder: `oil_change_alert`, per-station reminder interval.
- Receipt: `receipt_prefix + number + riyal`.
- Disbursement/expense: `expense_prefix + number + riyal`.

## Rebuild rules
1. Do not alter accounting/business event logic while replacing audio playback infrastructure.
2. Consolidate playback into one native playback engine/player and a single arbitration queue.
3. Irrigation-time announcements are highest priority; ERP prompts wait, yield at safe clip boundaries, and resume after time queue drains.
4. Do not interrupt a time announcement. Preserve FIFO order for queued time requests.
5. Validate bundle integrity and extraction; if cache is corrupt or incomplete, replace it automatically.
6. TTS fallback remains only for missing/unplayable audio or unsupported numeric values.
7. Tests and CI must validate bundle filenames, integrity, queue priority, and fallback behavior.
8. Device listening is still required for natural pronunciation, pacing, and clip trimming.

## Migration status (updated 2026-11-30)
- Unified bundle registered and old 3 ZIPs deleted from repo/assets: completed.
- Android cache/extraction moved to unified ZIP and manifest SHA-256 validation: implemented.
- Shared native MediaPlayer lane aliases with queue arbitration (irrigation time highest priority): implemented.
- CI validation switched to unified ZIP: implemented; current run pending.
- Analyze/build and runtime device testing: pending.

## Diesel remaining-balance prompt reliability fix (2026-11-30)
- Commit: `67a4b34432e9781e90648a2d7fa8ab08a2e90e14`.
- Beneficiary, worker, and partner selection now route diesel-balance announcements through one shared helper.
- The helper checks the selected system/source and selected party, fetches the current station-specific diesel balance, updates the form balance display, and announces only when positive and sound is enabled.
- This unifies selection-order behavior (party-first or diesel-source-first) and avoids relying on stale balance values.
- CI status for this commit was not returned by the workflow/status endpoints at the time of documentation; device audio verification remains required.
