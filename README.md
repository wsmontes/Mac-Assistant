# Mac Assistant

A personal AI assistant for macOS that lives in the menu bar, works in the background and extends itself. Ask it for a new window, a small tool or an automation and it builds one, shows it to you and keeps every version so you can undo.

Transcribing audio, video and WhatsApp exports is one of the things it can do, not the only one.

## What it does

- **Assistant.** Chat, or press **⌥Space** from any app for a quick panel. It runs on [OMP](https://github.com/can1357/oh-my-pi) over the Agent Client Protocol and uses the login you already have there. Keys for OpenAI, Anthropic and DeepSeek are stored in the Keychain.
- **Approvals you control.** *Ask Each Time*, *Guided* (rules in your own words, a work folder, never delete) or *Free* (the model is told to warn before anything irreversible).
- **Extensions.** Windows, tools and automations (declarative batch pipelines over folders), written by the assistant or by you. See below.
- **Transcription.** Apple's on-device engine, Whisper (models bundled in the app) or any OpenAI-compatible cloud API. Drop audio, video, a folder or a WhatsApp export and get `.txt`, `.md`, `.html`, `.json`, `.csv` or `.srt`.

## Extensions

An extension is a folder in `~/Library/Application Support/MacAssistant/Extensions/` with a `manifest.json` (validated against a published [JSON Schema](Sources/AssistantCore/Extensions/ExtensionSchema.swift)):

- **Windows** are small web apps shown in a native window. They get a macOS-style theme and a sandboxed `assistant` API: private storage, files in folders you approved, https to hosts you approved, the extension's own tools, notifications.
- **Tools** are scripts in any language. They read JSON on stdin and write JSON on stdout, and both the assistant and windows can call them.
- **Permissions** are declared in the manifest and approved by you once, and again if they change.
- **History.** Every change is committed to a git repository in that folder. The extension page has a Restore button.

The assistant gets the app's own tools through an MCP server (`assistant-mcp`, bundled in the app): `extension_docs`, `extension_create`, `extension_validate`, `extension_open_window`, `extension_run_tool`, `automation_run`, `extension_history`, `extension_revert`, plus the WhatsApp and transcription tools. It reads the guide the app writes to `EXTENSIONS.md` and builds from there. Windows reload on every save.

Links of the form `macassistant://open-window?extension=ID&window=ID` open a window, so other apps and scripts can use them too.

## Run

```sh
swift run MacAssistant              # development
./scripts/package.sh                # dist/MacAssistant.app and a .dmg, with Whisper models bundled
MODELS="" ./scripts/package.sh      # small build that downloads models on demand
swift test
```

Requires macOS 14 or later on Apple Silicon (Apple's transcription engine needs macOS 26) and, for the assistant, [OMP](https://github.com/can1357/oh-my-pi).

## Layout

| Path | What |
|---|---|
| `Sources/AssistantCore` | Transcription engines, WhatsApp parser, timelines, agent session and approval policy, extension store and schema |
| `Sources/MacAssistant` | The app: menu bar, quick panel, windows, extension host and bridge |
| `Sources/AssistantMCP` | The MCP tool server the assistant talks to |

## License

MIT
