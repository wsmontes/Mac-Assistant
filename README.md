# whisper-mac

Offline transcription for macOS. Drop in any audio or video file and get a transcript (`.txt`) or subtitles (`.srt`, `.vtt`). Native SwiftUI app built on [WhisperKit](https://github.com/argmaxinc/WhisperKit), which runs Whisper on the Apple Neural Engine and GPU.

## Engines

- **Apple (built-in)**: the macOS 26 on-device `SpeechAnalyzer`. No model to download manually, and the system manages the language assets. It has no automatic language detection, so "Auto-detect" uses the system language.
- **Whisper**: WhisperKit with a selectable model. Supports automatic language detection.

## Requirements

- macOS 14 or later, Apple Silicon (the Apple engine needs macOS 26 or later)
- Xcode 15 or later (Swift 5.9)

## Run

```sh
swift run WhisperMac
```

The first transcription with each model downloads it. After that, everything runs offline.

## Test

```sh
swift test
```

## Status

Early scaffold. Planned: progress reporting, batch queue, `.app` packaging, optional ffmpeg for rare formats.

## License

MIT
