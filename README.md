# whisper-mac

Offline transcription for macOS. Drop in any audio or video file and get a transcript (`.txt`) or subtitles (`.srt`, `.vtt`). Native SwiftUI app built on [WhisperKit](https://github.com/argmaxinc/WhisperKit), which runs Whisper on the Apple Neural Engine and GPU.

## Requirements

- macOS 14 or later, Apple Silicon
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
