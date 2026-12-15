# BoxReadAloud

Silent drag-a-box AI screen reader for macOS.

## Components

- `BoxReadMenuBar.swift` + `Info.plist`: Native macOS menu bar app (`/Applications/BoxReadAloud.app`) with:
  - 1-click capture / pause / resume
  - Customizable global hotkey (default `⌥⇧R`)
  - Live `AVAudioPlayer` playback with real-time speed control (`0.75x`–`2.0x`)
  - Chirp 3 HD voice selector
  - Read Clipboard support
  - Cloud (Keychain) & Offline (Out Loud) status + quick launcher
- `box-ocr.swift`: Native Apple Vision (`VNRecognizeTextRequest`) OCR binary (`~/.local/bin/box-ocr`).
- `box-read-aloud`: Silent `screencapture -i -x` → `box-ocr` → `box-read-tts` runner (`~/.local/bin/box-read-aloud`).
- `box-read-tts`: Python 3 TTS client using Google Cloud TTS Chirp 3 HD (`LINEAR16` WAV, API key stored in macOS Keychain under `box-read-aloud-gcloud-tts`) with automatic fallback to local Out Loud (`http://127.0.0.1:51730/api/v1/audio/speech`).
