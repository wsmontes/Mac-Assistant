# Mac Assistant

A personal AI assistant for macOS that lives in the menu bar, works in the background and extends itself. Ask it for a new window, a small tool or an automation and it builds one, shows it to you and keeps every version so you can undo.

Transcribing audio, video and WhatsApp exports is one of the things it can do, not the only one.

## Install

You need a Mac with Apple Silicon (M1 or later), macOS 15 or later, and a [DeepSeek key](https://platform.deepseek.com/api_keys). Open Terminal, paste this line and press Return:

```sh
curl -fsSL https://raw.githubusercontent.com/wsmontes/Mac-Assistant/main/install.sh | bash
```

It downloads the [latest release](https://github.com/wsmontes/Mac-Assistant/releases/latest) (about 300 MB), checks it, puts it in Applications and opens it. Paste your key in the window that appears. The assistant then checks the Mac and fixes what it can, asking before each change. Run the same line again to update: settings, memory and permissions stay.

What travels inside the app: the engine ([OMP](https://github.com/can1357/oh-my-pi)) and a speech model, so nothing else has to be installed first. What cannot travel is set up from the same window, and is optional: Apple's developer tools (only to build new windows and tools), larger speech models (downloaded when you choose one), and the Chrome extension (to work in your own Chrome).

**Prefer not to use Terminal?** Download `MacAssistant.zip` from the release, open it, move the app to Applications and open it. It is notarized by Apple.

If something stops working, open Settings > General > **Set Up and Repair…** and click **Check and Repair**.

## What it does

- **Assistant.** Chat, or press **⌥Space** from any app for a quick panel. It runs on [OMP](https://github.com/can1357/oh-my-pi) over the Agent Client Protocol and uses the login you already have there. Keys for OpenAI, Anthropic and DeepSeek are stored in the Keychain.
- **Approvals you control.** *Ask Each Time*, *Guided* (rules in your own words, a work folder, never delete) or *Free* (the model is told to warn before anything irreversible).
- **Extensions.** Windows, tools and automations (declarative batch pipelines over folders), written by the assistant or by you. See below.
- **Transcription.** Apple's on-device engine, Whisper (models bundled in the app) or any OpenAI-compatible cloud API. Drop audio, video, a folder or a WhatsApp export and get `.txt`, `.md`, `.html`, `.json`, `.csv` or `.srt`.

## Presence, initiative and openness

- **Voice.** Say the wake phrase ("hey mac", "assistente", editable). The chain is microphone level → speech gate → on-device transcription (Apple Speech or Whisper, never the cloud) → wake phrase → assistant. The model is called only after the phrase, so always-on listening costs no tokens. Answers to spoken questions are read aloud with the system voice (`AVSpeechSynthesizer`). Say "stop" to interrupt. Turning the microphone off cancels any in-flight transcription, and speech that ends while a previous utterance is still being transcribed is queued with its audio preserved instead of dropped. Auto language detection tries the user's languages with Portuguese/English fallback.
- **Initiative.** The assistant schedules its own routines (once, every N minutes, daily with weekdays). The app checks the clock locally and calls the model only when one is due. A daily run budget and quiet hours limit cost and interruptions. A routine that has nothing to say answers "quiet" and stays silent.
- **Memory.** Durable facts live in `Memory.sqlite` (cross-process SQLite transactions), with `origin` provenance and a contextual digest for conversations and the voice conductor. An existing `Memory.json` is migrated once and kept as `Memory.json.migrated`.
- **Tasks that survive restarts.** Background tasks are persisted in `Tasks.sqlite` with stable numbers, event history and a queue bounded to four concurrent tasks (including after relaunch). A task that was running when the app stopped becomes `interrupted` and is never re-executed automatically; queued tasks start when a slot is free.
- **One config file.** `~/Library/Application Support/MacAssistant/Config.json` holds every setting. Known keys are type-checked, `custom.*` is free-form, and the assistant reads and edits it with `config_get` and `config_set`.
- **Other agents.** `agent_list`, `agent_inspect` and `agent_ask` run Codex (`codex exec`), Claude Code (`claude -p`) and OMP, and read their `config.toml`, `AGENTS.md`, `CLAUDE.md` and `settings.json`. Add any CLI agent with `config_set agents.<id>`. Through `assistant-mcp --bridge`, external agents can start tasks with `from` and must pass the same `from` on `tasks`/`task_result`/`task_wait`/`task_steer`/`task_stop` to see or control only their own tasks.
- **Beyond the text box.** With `present` the assistant designs a floating glass card in HTML (charts, timers, plans, choices with buttons, small celebrations) with an optional system sound, a trackpad tap and narration. Links of the form `macassistant-say:text` send a reply back. Scenes have no network or disk access. While it hears, thinks or speaks, a small presence orb at the top of the screen breathes with your voice.
- **GitHub as memory.** `sync_now` (or `sync.auto`, every 15 minutes) keeps settings, memory, routines and extensions in a private repository you own, created with `gh` if missing. Every change is a commit, so any Mac can restore it. API keys stay in the Keychain and are never synced. Sync is locked across processes, rejects option-like remotes and symlinks from the repository, refuses to overwrite local state changed while a sync was running, and snapshots SQLite files with SQLite's online backup API instead of copying a live database.
- **Open standards, local first.** Agent Client Protocol and MCP for agents and tools, JSON Schema for manifests, JSON files for state, git for history, `macassistant://` links, system speech and voices. Everything is a plain file you can read and edit.

## Extensions

An extension is a folder in `~/Library/Application Support/MacAssistant/Extensions/` with a `manifest.json` (validated against a published [JSON Schema](Sources/AssistantCore/Extensions/ExtensionSchema.swift)):

- **Windows** are small web apps shown in a native window. They get a macOS-style theme and a sandboxed `assistant` API: private storage, files in folders you approved, https to hosts you approved, the extension's own tools, notifications.
- **Tools** are scripts in any language. They read JSON on stdin and write JSON on stdout, and both the assistant and windows can call them.
- **Permissions** are declared in the manifest and approved by you once, and again if the permissions or the extension's code change. `assistant.http.fetch` validates every redirect hop against `permissions.network` (https only, exact host) and caps response bodies at 5 MB.
- **History.** Every change is committed to a git repository in that folder. The extension page has a Restore button.

The assistant gets the app's own tools through an MCP server (`assistant-mcp`, bundled in the app): `extension_docs`, `extension_create`, `extension_validate`, `extension_open_window`, `extension_run_tool`, `automation_run`, `extension_history`, `extension_revert`, plus the WhatsApp, transcription, memory, routine, agent, sync and `environment_info` tools. `environment_info` returns a structured local catalogue of the host, paths, tools, agents, extensions and capabilities without scanning the network or changing anything. It reads the guide the app writes to `EXTENSIONS.md` and builds from there. Windows reload on every save; approval is bound to both permissions and a hash of the extension's code, so any file edit asks for approval again.

Links of the form `macassistant://open-window?extension=ID&window=ID` open a window, so other apps and scripts can use them too.

## Following the assistant

Pick how closely you follow in Settings: **Quiet** (only approvals and finished work), **Glance** (adds the menu bar status and a Watch button) or **Watch** (also a live view).

- **Interactive notifications.** An approval arrives with Allow and Deny buttons and is grouped with the others. A high-risk action (delete, `sudo`, a destructive command) never offers Allow in the banner: it can only be approved inside the app, where the whole action is on screen. Risk is computed by code from the raw action. A model only writes the wording, and the raw action is always shown under the title.
- **Wording by the model.** Notification text for approvals and finished work is written by a short model call. The notification appears at once with plain text and is replaced when the model answers, about three seconds later. If the call fails or is slow, the plain text stays. Turn it off in Settings.
- **Live view.** When the assistant operates another app (a browser, Finder), a small floating window mirrors it, even from another Space, with the current step, Pin, Take over and Stop. It uses ScreenCaptureKit and needs Screen Recording.
- **Activity.** A log of what the assistant did, with a "Catch me up" summary.
- **Call it from anywhere.** ⌥Space, the menu bar, the Services menu (select text, right-click, Ask Mac Assistant; or send files), `macassistant://ask?q=...&send=1` for Shortcuts and scripts, voice, and the Stage.

## First run and permissions

The first time it opens, Mac Assistant asks for your DeepSeek key, tests it, and runs one task that checks the Mac and repairs what it can (`setup_check` is the tool behind it). The same window walks you through every permission macOS will ask for, each with its reason: notifications, microphone and speech (voice), your Documents, Desktop and Downloads folders, accessibility (working in other apps) and screen recording (live view). Each one is optional except notifications, which are recommended. "Allow Everything" asks for them in turn. Review them later in Settings.

`scripts/package.sh` signs the app with your Apple Development or Developer ID certificate from the Keychain. That keeps one stable identity, so macOS remembers the permissions you grant across rebuilds. With an ad-hoc signature every build looks like a new app and macOS asks again. Override with `SIGN_IDENTITY="..."`, or `SIGN_IDENTITY=-` for ad-hoc.

## Run

```sh
swift run MacAssistant              # development
./scripts/package.sh                # dist/MacAssistant.app and a .dmg, with Whisper models bundled
# Move the app to /Applications once. From then on self_update replaces it there (see "Updating itself").
MODELS="" ./scripts/package.sh      # small build that downloads models on demand
RELEASE=1 ./scripts/package.sh      # what other people download: engine and speech model inside, plus the .zip for install.sh.
                                    # Needs a Developer ID certificate, and NOTARY_KEY, NOTARY_KEY_ID and NOTARY_ISSUER
swift test
```

Requires macOS 15 or later on Apple Silicon (Apple's transcription engine needs macOS 26) and, for a build from source, [OMP](https://github.com/can1357/oh-my-pi) in your PATH (the release carries its own). Building the app bundle also needs Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), because only Xcode extracts the App Intents metadata.

## Updating itself

When the assistant changes its own source code it calls the `self_update` tool, which runs `scripts/self-update.py` (shipped inside the app). The updater saves the exact source as a git ref (`refs/self-update/<id>`, untracked files included, branch untouched), runs the tests, builds into a staging folder, and installs only if the new app satisfies the running app's signing requirement. macOS ties permissions to that requirement, so they survive. It then waits until no task is running, swaps the app, relaunches it and checks the process, the bridge, the tools and the databases. If anything fails, the previous version comes back. The result arrives as a notification and as a background task, so the assistant can carry on or repair its change (at most twice in a row).

```sh
scripts/self-update.py start --reason "what changed" --now   # by hand
scripts/self-update.py status
scripts/self-update.py rollback --now
```

`package.sh` refuses to overwrite a running app and refuses to sign ad hoc unless you set `SIGN_IDENTITY=-`. In Free mode the assistant may update itself without asking; in Guided and Ask Each Time it asks first. Since it can edit its own source, the limits below hold only as far as you trust the changes it installs; every installed source stays in git for review.

## Spotlight, Shortcuts and Siri

The app exposes App Intents: Ask Mac Assistant, Transcribe, Remember, Catch Me Up and Open. They appear in Spotlight, Shortcuts and Siri after the first launch. Your windows and memories are indexed in Core Spotlight, so they show up when you search.

## Layout

| Path | What |
|---|---|
| `Sources/AssistantCore` | Transcription engines, WhatsApp parser, timelines, agent session and approval policy, extension store and schema |
| `Sources/MacAssistant` | The app: menu bar, quick panel, windows, extension host and bridge |
| `Sources/AssistantMCP` | The MCP tool server the assistant talks to |
| `scripts/connect-agents.sh` | Configures Codex/Claude Code to use `assistant-mcp --bridge` |

## Bridge and limitations

- **Agent bridge.** `assistant-mcp --bridge` forwards MCP over an authenticated loopback HTTP server (`ConductorServer`). Responses are always valid JSON-RPC (including parse errors, 401, method-not-found, invalid params and tool timeouts), HTTP headers/bodies are bounded (16 KB / 4 MB), concurrent requests are handled with serialized writes, and tool calls have a configurable timeout. `assistant-mcp --bridge-check` prints a local, read-only connection diagnostic.
- **Agent identity is cooperative.** The bridge uses one bearer token per app. The `from` field identifies an agent to scope its tasks (`tasks`, `task_result`, `task_wait`, `task_steer`, `task_stop`) and memory provenance (`agent:<name>`), but a local process that holds the token could claim another name. Tokens and `bridge.json` stay at mode `0600`.
- **No external automatic replay.** Tasks left `running` by a crash or quit are marked `interrupted` with their history; they are never restarted. Only tasks that never ran (`queued`) resume on activation, within the four-task limit.
- **Extension tools.** Manifest-declared tool scripts are executed through a shell-free process runner with concurrent stdout/stderr draining, timeouts and cancellation. Window approval is bound to permissions + code hash; direct `extension_run_tool` calls from the MCP server rely on the manifest's declared permissions.
- **Memory file format.** SQLite databases are not encrypted at rest; they live in the user's Application Support folder with default permissions. The legacy `Memory.json` is imported in a committed transaction first and only then renamed to a `.migrated` backup; a corrupt or unreadable legacy file is left untouched.
- **Task storage errors.** If `Tasks.sqlite` cannot be opened, task starts/history queries report the error explicitly and the app shows a notification; it never falls back to an in-memory store that would silently lose history.
- **Remote MCP path is not supported.** The HTTP bridge binds loopback only; `--bridge` uses local bearer auth and validates that `bridge.json` points to localhost.
- **Sync conflicts.** If two machines change the same synced file, sync aborts the rebase and reports the conflict instead of overwriting; resolve in `Sync/` and run again.

## License

MIT

## Safety rules the assistant cannot change

- It cannot edit `voice.*`, `initiative.*` or `agents.*` in `Config.json`. Those switch on the microphone, set how much it may spend on its own and define which programs it can run, so only you change them, in Settings or in the file.
- In Guided mode, handing a task to another agent (`agent_ask`) always asks first, because that agent follows its own rules.
- Scheduled routines run while you are away, so they may only read, search and notify. Anything that changes something is refused, in every mode.

