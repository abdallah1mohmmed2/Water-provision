# MP3 irrigation-time assets

The source archive was inspected and validated: 76 MP3 files, all parseable by ffprobe. Total playback length is about 173 seconds.

Expected original names:
- `n_1.mp3` to `n_59.mp3`
- `h_1.mp3` to `h_12.mp3`
- `from.mp3`, `to.mp3`, `and.mp3`, `am.mp3`, `pm.mp3`

The prepared ZIP places them under the intended Flutter destination: `assets/audio/irrigation_time/`.

The original 76-clip bundle is included and playback is wired through Android `MediaPlayer`. The five user-provided replacement clips are stored in `extras_audio (1).zip` and overlaid at cache extraction time. Arabic TTS remains a fallback if MP3 playback fails. See `docs/irrigation-time-voice.md` for implementation notes and remaining verification.

## ERP alert voice bundle

- `erp_alerts_audio.zip` contains 125 recorded MP3 clips for event prompts and number composition.
- It is registered as a Flutter asset and extracted by Android into the app cache.
- Clip inventory and MP3 validation are enforced in CI; spoken quality still needs device listening.
- See `docs/audio-system.md` for event mapping, number sequence rules, and reminder behavior.
