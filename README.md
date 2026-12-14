# mac-assistant

Offline transcription for macOS. Drop in any audio or video file and get a transcript (`.txt`) or subtitles (`.srt`, `.vtt`). Native SwiftUI app built on [WhisperKit](https://github.com/argmaxinc/WhisperKit), which runs Whisper on the Apple Neural Engine and GPU.

## Using it

Mac Assistant lives in the menu bar. Click the waveform icon, drop audio or video onto the popover (or use Choose File…), and a notification appears when the transcript is ready. Open the main window to read, copy or export `.txt`, `.srt` and `.vtt`. Files sent with Finder's "Open With" go straight to the queue. Settings (⌘,) cover launch at login, Dock visibility, engine, model and language.

## Assistant

The Assistant tab runs [OMP](https://github.com/can1357/oh-my-pi) over the Agent Client Protocol and gives it Mac Assistant's own tools through an MCP server (`assistant-mcp`, bundled in the app): inspect and export WhatsApp chats, scan folders, transcribe files and folders. Every action the agent takes passes through an approval policy:

- **Ask Each Time**: actions that change something wait for you.
- **Guided**: your rules in plain language, plus a work folder and "never delete or overwrite", checked on every action.
- **Free**: nothing asks, and the agent is told to say what it will do before anything irreversible.

Provider keys (OpenAI, Anthropic, DeepSeek) are stored in the macOS Keychain and handed to OMP only while it runs. Cloud transcription uses any server with OpenAI's `/audio/transcriptions` endpoint.

## Adding another engine (AI)

Conform to `TranscriptionEngine` in `Sources/AssistantCore/TranscriptionEngine.swift`, then add a case to `EngineID` and `Engines.make`. The queue, UI and exports need no changes.

## Engines

- **Apple (built-in)**: the macOS 26 on-device `SpeechAnalyzer`. No model to download manually, and the system manages the language assets. It has no automatic language detection, so "Auto-detect" uses the system language.
- **Whisper**: WhisperKit with a selectable model. Supports automatic language detection.

## Requirements

- macOS 14 or later, Apple Silicon (the Apple engine needs macOS 26 or later)
- Xcode 15 or later (Swift 5.9)

## Run

```sh
swift run MacAssistant            # development
./scripts/package.sh            # builds dist/MacAssistant.app and a .dmg, with models bundled
MODELS="" ./scripts/package.sh  # small build that downloads models on demand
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
