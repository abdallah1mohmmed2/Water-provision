# Unified audio asset

- The previous separate irrigation-time, ERP, and replacement ZIP assets have been removed.
- Single bundle: `saqia_audio_bundle.zip` (201 MP3s; root folder inside ZIP is `saqia_audio_bundle/`).
- Manifest: `../saqia_audio_manifest.json`, containing the expected SHA-256 and MP3 count.
- CI verifies bundle SHA-256, all 201 required clip names, and ffprobe readability.
- Android extracts into one versioned cache, validates the bundle checksum and extracted files, and uses one shared MediaPlayer lane with irrigation-time priority.
- Spoken quality, trims, and priority handoff still require listening on a physical Android device.

See `docs/audio-system.md` and `docs/irrigation-time-voice.md` for event mapping and implementation details.
