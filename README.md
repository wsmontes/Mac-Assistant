# Mac Assistant

A personal AI assistant for macOS that lives in the menu bar, works in the background and extends itself. Ask it for a new window, a small tool or an automation and it builds one, shows it to you and keeps every version so you can undo.

Transcribing audio, video and WhatsApp exports is one of the things it can do, not the only one.

## What it does

- **Assistant.** Chat, or press **⌥Space** from any app for a quick panel. It runs on [OMP](https://github.com/can1357/oh-my-pi) over the Agent Client Protocol and uses the login you already have there. Keys for OpenAI, Anthropic and DeepSeek are stored in the Keychain.
- **Approvals you control.** *Ask Each Time*, *Guided* (rules in your own words, a work folder, never delete) or *Free* (the model is told to warn before anything irreversible).
- **Extensions.** Windows, tools and automations (declarative batch pipelines over folders), written by the assistant or by you. See below.
- **Transcription.** Apple's on-device engine, Whisper (models bundled in the app) or any OpenAI-compatible cloud API. Drop audio, video, a folder or a WhatsApp export and get `.txt`, `.md`, `.html`, `.json`, `.csv` or `.srt`.

## Presence, initiative and openness

- **Voice.** Say the wake phrase ("hey mac", "assistente", editable). The chain is microphone level → speech gate → on-device transcription (Apple Speech or Whisper, never the cloud) → wake phrase → assistant. The model is called only after the phrase, so always-on listening costs no tokens. Answers to spoken questions are read aloud with the system voice (`AVSpeechSynthesizer`). Say "stop" to interrupt.
- **Initiative.** The assistant schedules its own routines (once, every N minutes, daily with weekdays). The app checks the clock locally and calls the model only when one is due. A daily run budget and quiet hours limit cost and interruptions. A routine that has nothing to say answers "quiet" and stays silent.
- **Memory.** Durable facts live in `Memory.json`, and a capped digest is added to each conversation.
- **One config file.** `~/Library/Application Support/MacAssistant/Config.json` holds every setting. Known keys are type-checked, `custom.*` is free-form, and the assistant reads and edits it with `config_get` and `config_set`.
- **Other agents.** `agent_list`, `agent_inspect` and `agent_ask` run Codex (`codex exec`), Claude Code (`claude -p`) and OMP, and read their `config.toml`, `AGENTS.md`, `CLAUDE.md` and `settings.json`. Add any CLI agent with `config_set agents.<id>`.
- **Beyond the text box.** With `present` the assistant designs a floating glass card in HTML (charts, timers, plans, choices with buttons, small celebrations) with an optional system sound, a trackpad tap and narration. Links of the form `macassistant-say:text` send a reply back. Scenes have no network or disk access. While it hears, thinks or speaks, a small presence orb at the top of the screen breathes with your voice.
- **GitHub as memory.** `sync_now` (or `sync.auto`, every 15 minutes) keeps settings, memory, routines and extensions in a private repository you own, created with `gh` if missing. Every change is a commit, so any Mac can restore it. API keys stay in the Keychain and are never synced.
- **Open standards, local first.** Agent Client Protocol and MCP for agents and tools, JSON Schema for manifests, JSON files for state, git for history, `macassistant://` links, system speech and voices. Everything is a plain file you can read and edit.

## Extensions

An extension is a folder in `~/Library/Application Support/MacAssistant/Extensions/` with a `manifest.json` (validated against a published [JSON Schema](Sources/AssistantCore/Extensions/ExtensionSchema.swift)):

- **Windows** are small web apps shown in a native window. They get a macOS-style theme and a sandboxed `assistant` API: private storage, files in folders you approved, https to hosts you approved, the extension's own tools, notifications.
- **Tools** are scripts in any language. They read JSON on stdin and write JSON on stdout, and both the assistant and windows can call them.
- **Permissions** are declared in the manifest and approved by you once, and again if they change.
- **History.** Every change is committed to a git repository in that folder. The extension page has a Restore button.

The assistant gets the app's own tools through an MCP server (`assistant-mcp`, bundled in the app): `extension_docs`, `extension_create`, `extension_validate`, `extension_open_window`, `extension_run_tool`, `automation_run`, `extension_history`, `extension_revert`, plus the WhatsApp and transcription tools. It reads the guide the app writes to `EXTENSIONS.md` and builds from there. Windows reload on every save.

Links of the form `macassistant://open-window?extension=ID&window=ID` open a window, so other apps and scripts can use them too.

## Following the assistant

Pick how closely you follow in Settings: **Quiet** (only approvals and finished work), **Glance** (adds the menu bar status and a Watch button) or **Watch** (also a live view).

- **Interactive notifications.** An approval arrives with Allow and Deny buttons and is grouped with the others. A high-risk action (delete, `sudo`, a destructive command) never offers Allow in the banner: it can only be approved inside the app, where the whole action is on screen. Risk is computed by code from the raw action. A model only writes the wording, and the raw action is always shown under the title.
- **Wording by the model.** Notification text for approvals and finished work is written by a short model call. The notification appears at once with plain text and is replaced when the model answers, about three seconds later. If the call fails or is slow, the plain text stays. Turn it off in Settings.
- **Live view.** When the assistant operates another app (a browser, Finder), a small floating window mirrors it, even from another Space, with the current step, Pin, Take over and Stop. It uses ScreenCaptureKit and needs Screen Recording.
- **Activity.** A log of what the assistant did, with a "Catch me up" summary.
- **Call it from anywhere.** ⌥Space, the menu bar, the Services menu (select text, right-click, Ask Mac Assistant; or send files), `macassistant://ask?q=...&send=1` for Shortcuts and scripts, voice, and the Stage.

## First run and permissions

The first time it opens, Mac Assistant walks you through every permission macOS will ask for, each with its reason: notifications, microphone and speech (voice), your Documents, Desktop and Downloads folders, and screen recording (live view). Each one is optional except notifications, which are recommended. "Allow Everything" asks for them in turn. Review them later in Settings.

`scripts/package.sh` signs the app with your Apple Development or Developer ID certificate from the Keychain. That keeps one stable identity, so macOS remembers the permissions you grant across rebuilds. With an ad-hoc signature every build looks like a new app and macOS asks again. Override with `SIGN_IDENTITY="..."`, or `SIGN_IDENTITY=-` for ad-hoc.

## Run

```sh
swift run MacAssistant              # development
./scripts/package.sh                # dist/MacAssistant.app and a .dmg, with Whisper models bundled
MODELS="" ./scripts/package.sh      # small build that downloads models on demand
swift test
```

Requires macOS 15 or later on Apple Silicon (Apple's transcription engine needs macOS 26) and, for the assistant, [OMP](https://github.com/can1357/oh-my-pi). Building the app bundle also needs Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), because only Xcode extracts the App Intents metadata.

## Spotlight, Shortcuts and Siri

The app exposes App Intents: Ask Mac Assistant, Transcribe, Remember, Catch Me Up and Open. They appear in Spotlight, Shortcuts and Siri after the first launch. Your windows and memories are indexed in Core Spotlight, so they show up when you search.

## Layout

| Path | What |
|---|---|
| `Sources/AssistantCore` | Transcription engines, WhatsApp parser, timelines, agent session and approval policy, extension store and schema |
| `Sources/MacAssistant` | The app: menu bar, quick panel, windows, extension host and bridge |
| `Sources/AssistantMCP` | The MCP tool server the assistant talks to |

## License

MIT

## Safety rules the assistant cannot change

- It cannot edit `voice.*`, `initiative.*` or `agents.*` in `Config.json`. Those switch on the microphone, set how much it may spend on its own and define which programs it can run, so only you change them, in Settings or in the file.
- In Guided mode, handing a task to another agent (`agent_ask`) always asks first, because that agent follows its own rules.
- Scheduled routines run while you are away, so they may only read, search and notify. Anything that changes something is refused, in every mode.

