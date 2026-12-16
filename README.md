# BoxReadAloud

A lightweight, native macOS drag-a-box AI screen reader. Select any region on your screen (or read from your clipboard) and listen using Google Cloud **Chirp 3 HD** neural voices online, with automatic offline fallback to a local **Kokoro-82M** TTS server (**Out Loud**).

## Features

- **Silent Drag-a-Box Capture**: Uses `screencapture -i -x` so there is no camera shutter click or Shortcuts chime.
- **Native Apple Vision OCR**: Extracts text on-device using `VNRecognizeTextRequest` (accurate mode with language correction—the same engine behind macOS Live Text).
- **1-Click Native Menu Bar App (`BoxReadAloud.app`)**:
  - **Quick Action** (left-click by default, or swap with right-click in **Click Behavior ▸**): trigger your chosen default action (**Read Box Aloud**, **Read Clipboard**, or **Copy & Read Selection**), **pause** mid-sentence, or **resume** cleanly.
  - **Stop Audio** in the dropdown to stop playback and clear any remaining chunks.
- **Copy & Read Selection**: Simulates `⌘C` on any highlighted text and immediately reads the clipboard.
- **Live Speed Control (`0.75x` – `2.0x`)**: Uses `AVAudioPlayer` (`enableRate = true`) so changing playback speed takes effect **immediately mid-sentence** without restarting.
- **Chirp 3 HD Voice Switcher**: Switch between 8 Google Cloud Chirp 3 HD voices (`Aoede`, `Kore`, `Leda`, `Zephyr`, `Puck`, `Charon`, `Fenrir`, `Orus`) right from the menu bar.
- **Read Clipboard**: Read long multi-page articles or documents copied with `⌘C` without screenshotting page by page.
- **Per-Action Customizable Global Hotkeys**: Independent hotkeys for **Read Box Aloud** (`⌥⇧R`), **Read Clipboard** (`⌥⇧C`), and **Copy & Read Selection** (`⌥⇧X`), each with its own **Change Shortcut…** recorder right underneath it in the menu.
- **Secure Keychain Storage**: Stores the Google Cloud API key in macOS Keychain (`box-read-aloud-gcloud-tts`)—no plaintext secrets on disk.
- **Automatic Offline Fallback**: Automatically falls back to local Out Loud (`http://127.0.0.1:51730/api/v1/audio/speech`) when offline, with a menu bar status indicator and 1-click launcher.

## Tech Stack & What Was Used

| Component | Language / Tech | Purpose |
| :--- | :--- | :--- |
| [BoxReadMenuBar.swift](BoxReadMenuBar.swift) | **Swift** (`AppKit`, `AVFoundation`, `Carbon.HIToolbox`) | Menu bar UI, `AVAudioPlayer` live speed/pause/stop, Carbon global hotkey, shortcut recorder |
| [box-ocr.swift](box-ocr.swift) | **Swift** (`Vision`, `AppKit`) | Fast native on-device OCR CLI |
| [box-read-tts](box-read-tts) | **Python 3** (standard library only) | OCR text cleanup, 2,500-char sentence chunking, Keychain lookup, Google Cloud TTS (`LINEAR16` WAV) + Out Loud fallback |
| [box-read-aloud](box-read-aloud) | **Zsh** | Orchestrates silent `screencapture -i -x` → `box-ocr` → `box-read-tts` |

## Dependencies

- **macOS** (with Xcode Command Line Tools / `swiftc` to build)
- **Python 3** (macOS system `/usr/bin/python3`; uses only standard library modules—no `pip` packages required)
- **Google Cloud Text-to-Speech API key** *(optional, for Chirp 3 HD online voices)*
- **[Out Loud](https://github.com/light-cloud-com/out-loud)** *(optional, for local offline Kokoro-82M TTS fallback on port `51730`)*

## Setup

```zsh
# 1. Build the OCR CLI and install scripts
mkdir -p ~/.local/bin
swiftc -O box-ocr.swift -o ~/.local/bin/box-ocr
cp box-read-aloud box-read-tts ~/.local/bin/
chmod +x ~/.local/bin/box-read-aloud ~/.local/bin/box-read-tts

# 2. Build and sign BoxReadAloud.app
mkdir -p /Applications/BoxReadAloud.app/Contents/MacOS
cp Info.plist /Applications/BoxReadAloud.app/Contents/Info.plist
swiftc -O BoxReadMenuBar.swift -o /Applications/BoxReadAloud.app/Contents/MacOS/BoxReadAloud
codesign --force --deep --sign - /Applications/BoxReadAloud.app

# 3. (Optional) Store your Google Cloud TTS API key in macOS Keychain
security add-generic-password -U -a "$USER" -s "box-read-aloud-gcloud-tts" -w "YOUR_API_KEY"

# 4. Launch
open /Applications/BoxReadAloud.app
```

## Permissions

- **Screen Recording**: Required for **Read Box Aloud** (`screencapture -i -x`). macOS will prompt on your first capture.
- **System & App Protection Overrides** *(or **Accessibility** on older macOS)*: Required for **Copy & Read Selection** so `BoxReadAloud.app` can send `⌘C` to the active app. Enable it under **System Settings → Privacy & Security → System & App Protection Overrides** (or **Accessibility**).

