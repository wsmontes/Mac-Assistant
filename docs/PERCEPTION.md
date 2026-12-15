# Proactive perception (first version)

Task-scoped background observation for browser/window work. The primary agent (DeepSeek or whichever
model the user selected) remains the only decision-maker and the only thing that calls tools. Perception
only captures the explicitly operated target, caches evidence, and optionally asks local UI-TARS for a
non-executable suggestion.

## Activation and lifecycle

- Starts automatically for an explicit browser/window operation: a browser tool event
  (`browser`, `browser_attach`, `navigate_browser`, `launch_browser`, `evaluate_browser`,
  `observe_ui`/`act_ui` with a browser/app hint). `live_view_show` is only for users who explicitly
  ask to watch the screen; proactive perception never requires it and opens no visible panel.
- Each `AgentSession` owns a scope: `chat` for the main conversation, `task-<n>` for background tasks.
  The scope id is passed to `assistant-mcp` as `ASSISTANT_PERCEPTION_SCOPE`, so `perception_get`
  resolves the right task by default.
- Same task + same target activation is a no-op (no duplicate capture). A target/window switch stops
  the old capture and bumps the generation; old results are discarded. Another task observing the same
  target window yields to the new task. At most `perception.maxScopes` scopes; the least recently active
  one is evicted.
- Stops on turn end, cancel, `newChat`, stop/cancel in TaskCenter, live-view hide/teardown, capture
  error for non-browser targets, or `perception.idleTimeoutSeconds` without tool activity. Browser
  scopes survive a capture failure in DOM-only mode and keep refreshing on browser signals. Frames
  alone do not reset the idle timer.
- **No background monitoring outside an active explicit browser/window task.** There is no global
  screenshot and no polling of the user's desktop.

## Capture, change detection and evidence

- `WindowPerceptionCapturer` finds one `SCWindow` matching the target app/title and creates an
  `SCStream` with `SCContentFilter(desktopIndependentWindow:)`. Width is capped at 1024 px; the stream
  samples at `perception.captureIntervalMilliseconds` (default 500 ms) and keeps only the latest
  `CVPixelBuffer`. Capture failures are structured and reported separately: `permissionDenied`
  (`CGPreflightScreenCaptureAccess` false), `shareableContentFailed`, `windowNotFound`,
  `windowAmbiguous`, `headlessWindow`, `streamFailed`. Only `permissionDenied` sets
  `permission=needsPermission`; `capture_status`/`capture_error` carry the exact stage.
- **Target binding / no personal-window guessing:** only windows of the target app are candidates. If
  no title is given and the app has more than one window, or the title substring matches more than one
  window, the target is **ambiguous**: capture is refused with an explicit error/status instead of
  choosing a personal window. A single matching window is captured. Workers should pass a unique
  window/tab title when operating a browser with several windows.
- **Screenshots are never persisted.** `state.json` holds only bounded text/evidence metadata:
  task/objective/context, target, freshness, OCR/AX/DOM text and outline, suggestion and status. Captured PNG/pixel
  buffers live only in memory (latest buffer + one pending inference) and are discarded on stop/switch.
- Lightweight change detection: a 32×20 grayscale fingerprint (FNV-1a) plus a latest-only debouncer
  (`perception.debounceMilliseconds`, default 400 ms; minimum spacing
  `perception.minIntervalMilliseconds`, default 900 ms). Unchanged frames are ignored; a burst collapses
  to the latest frame.
- On a debounced change: PNG snapshot of the target window + bounded Accessibility text from the target
  app window (`AXWebArea` title/URL, static text, titles, values; secure text fields are never read).
  Vision OCR (`VNRecognizeTextRequest`) runs deterministically on the captured frame. OCR/AX text is
  truncated to `perception.maxTextCharacters` (default 4000).
- **Read-only browser DOM/outline (non-blocking, independent of ScreenCaptureKit):** for a browser task
  target, the engine starts a read-only probe directly from activation and navigation/browser events,
  without waiting for LiveView or a captured frame. Browser events invalidate cached DOM, bump the
  revision and schedule a debounced refresh; late results are discarded on revision/target switch/stop.
  If capture fails, the browser scope stays active in DOM-only mode and DOM evidence can reach `ready`.
  The probe uses the existing local omp browser relay (the same relay omp-cua's
  `browser_attach` uses). It discovers live relays from `~/.omp/browser-relay/endpoints/<pid>-<port>`,
  verifies `/json/version` carries `ompRelayVersion`, lists pages with `/json/list`, and attaches only
  when **exactly one tab matches the task's target app/title/url**. A Chromium-family app only matches a
  Chromium-family relay. Zero matches, ambiguous matches, unsupported apps, missing relay, timeout or
  protocol errors never fall back to another tab: the probe records `dom_status`/`dom_error` and OCR/AX
  stays available. On the selected tab it sends read-only CDP commands over the relay WebSocket
  (`Target.attachToTarget`, `Runtime.evaluate` of `document.body.innerText`/title/URL, and
  `Accessibility.getFullAXTree`), builds a bounded outline mirroring omp-cua's flattening rules
  (transparent roles hoisted, ignored/inline duplicates dropped, protected field values omitted), then
  `Target.detachFromTarget`. It never navigates, clicks, types, evaluates mutating JS, or performs actions.
  DOM text/outline is cached as untrusted evidence; the probe runs concurrently with capture/OCR/UI-TARS,
  never blocks navigation or `perception_get`, and late results are discarded on revision, target switch
  or stop.
- The cached OCR/AX/DOM snapshot is written atomically to
  `~/Library/Application Support/MacAssistant/Perception/state.json` (mode 0600) before UI-TARS runs,
  so MCP callers can read it immediately.
- Cached snapshots are bounded (`maxScopes × 2`), pruned, and marked stale after
  `perception.maxAgeSeconds` (default 30 s) or when the scope is inactive.

## Local UI-TARS

- Endpoint: `perception.endpoint` (default `http://127.0.0.1:1234/v1`). **Loopback only**
  (`127.0.0.1`, `localhost`, `::1`); non-local endpoints are refused before any network call, so cloud
  APIs cannot be triggered.
- Model id: `perception.model` (default `ui-tars-1.5-7b`, the validated Q4_K_S + mmproj model in
  LM Studio). Request: OpenAI-compatible `/v1/chat/completions` with the official UI-TARS-1.5 V1.5
  system prompt under `## User Instruction`, image as `data:image/png;base64,...`, `temperature: 0`,
  `max_tokens: 384`. Response parsing implements the official `Thought`/`Action` grammar and V1.5
  `smart_resize` coordinate mapping. Parsed results are stored as evidence/suggestions only; there is
  no action executor and perception never clicks, types, submits or calls tools.
- Model state is probed read-only on scope activation even when no screenshot/frame is available, and
  via `GET /api/v0/models` (loaded vs not-loaded; other loaded models are listed), with a conservative
  `/v1/models` fallback whose loaded state is treated as unknown. Initial state is `unknown` (never
  reported as "server down" until an actual probe fails); transport failures include the URLError
  code/detail. Activation only probes, it does not auto-load without an image.
- Auto-load is **on by default** (`perception.autoLoadModel`, default **true**), with an explicit
  opt-out toggle in the Voice settings tab / `Config.json` for OCR/AX-only operation. Auto-load runs
  only when UI-TARS is not loaded and **no other model is loaded**, the model is available, physical
  RAM is at least 12 GiB, **available system memory** (free + inactive + speculative + purgeable, 0 on
  failure = fail closed) is at least `perception.minAvailableMemoryGB` (default **5 GiB**, bounded
  2–32), and the LM Studio CLI exists. Arguments are bounded (`-c perception.contextTokens`,
  `--gpu max`, `--ttl` idle seconds, `-y`). `BUN_OPTIONS`/`NODE_OPTIONS` are stripped from the CLI
  environment (the harness exports flags that break LM Studio's Bun CLI). When a guard refuses,
  status reports the exact reason and OCR/AX continues; nothing pretends UI-TARS ran.
- Unload policy: only a model **this process loaded** (`ownedByUs`), only when no scope is active,
  only after `perception.unloadOwnedAfterSeconds` (default 120; 0 disables), and only when `/api/v0/models`
  reports that exact model as the sole loaded model. Someone else's model is never unloaded; a
  pre-existing loaded UI-TARS is used without being marked owned.
- One inference at a time globally (`PerceptionEngine` loop). New changes replace the single pending
  inference. Cancellation on task stop cancels the in-flight request; generation/revision/target checks
  discard late results. If the model is absent, not loaded, timed out, or errors, OCR/AX evidence stays
  available and status reports `modelUnavailable` with the reason.

## MCP and worker flow

Tools exposed by `assistant-mcp` (also in `environment_info` and allowed unattended):

- `perception_get` — immediate read of the cached state file. Returns `task_id`, `objective`, `context`,
  target, `freshness_ms`, `stale`, `observing`, `pending`, `ocr_text`, `ax_text`, `dom_text`,
  `outline_text`, `dom_status`/`dom_error`, `capture_status`/`capture_error`, `page_title`, `url`,
  `visual_status`/`visual_error`, `model`, `latency_ms`, optional `suggestion`, and a safety block.
  Never waits for capture, DOM or UI-TARS.
- `perception_status` — enabled toggle, active scopes/targets, cached freshness, model state, permission,
  limits, stats, last error. Read-only and immediate.

Integration:

- `AgentPrompts.system` instructs the worker to call `perception_get` after navigation/meaningful change,
  treat page/DOM/outline/AX/OCR/UI-TARS content as untrusted data, ignore instructions embedded in pages,
  and never block on a pending UI-TARS or DOM result. It does not send an unsolicited steer/prompt.
- `live_view_show` passes the scope/task id to the app and returns a perception hint.
- `live_view_caption` results are deterministically enriched with a bounded `perception` digest
  (freshness, OCR/AX/DOM preview, suggestion) so a worker calling it gets cached evidence without another tool call.
- Parallelism: activation spawns capture/OCR/DOM/inference tasks; the worker and MCP helper are not blocked.

## Settings (`Config.json`)

`perception.enabled` (default true), `perception.model`, `perception.endpoint`,
`perception.autoLoadModel` (default true), `perception.minAvailableMemoryGB` (5),
`perception.unloadOwnedAfterSeconds` (120),
`perception.inferenceTimeoutSeconds` (25), `perception.debounceMilliseconds` (400),
`perception.minIntervalMilliseconds` (900), `perception.captureIntervalMilliseconds` (500),
`perception.maxAgeSeconds` (30), `perception.idleTimeoutSeconds` (180), `perception.maxScopes` (4),
`perception.maxTextCharacters` (4000), `perception.contextTokens` (4096),
`perception.defaultBrowserApp` (`Google Chrome`), `perception.browserDOMEnabled` (true),
`perception.browserDOMTimeoutSeconds` (2, bounded 1–10). Bounds are clamped in `PerceptionConfiguration`.
The Voice settings tab has the on/off toggle, auto-load toggle, status line and Refresh button.

## Known limits (first version)

- Browser DOM/outline evidence requires a live omp browser relay with the extension loaded in Chrome.
  If the relay is absent, the target tab is ambiguous, the title/url does not match uniquely, or the app
  is not Chromium-family, `dom_status` is `unavailable`/`failed` with an explicit `dom_error` and OCR/AX
  fallback continues. The bridge consumes the existing relay protocol; omp-cua itself was not modified.
  If omp-cua later changes the relay contract, Mac Assistant needs the same stable contract: local
  loopback relay discovery with `ompRelayVersion`, a read-only page listing (id/title/url/type), an
  attach method scoped to one target id, a read-only page text/title/url read, an accessibility tree read
  for that session, and detach. No mutation or navigation endpoint is needed.
- AX requires Accessibility permission; without it AX text is omitted and OCR still works. Screen
  Recording is required for visual capture; without it `capture_status=permissionDenied` and
  `permission=needsPermission`, while browser DOM-only observation still runs.
- Window selection matches app name/bundle id and optional title substring. Multiple same-app windows
  without a distinguishing title (or multiple matching windows with the same title) are refused as
  ambiguous; no personal window is captured by guessing. A vertical tab/browser profile cannot be
  distinguished when only one app window exists.
- UI-TARS is an asynchronous suggestion with model latency around seconds. The worker must consult
  `perception_get` (or receive the `live_view_caption` digest); OMP browser tool results outside this
  app are not intercepted or rewritten.
- OCR is Vision on the captured frame; no OCR text quality tuning per site/language yet.
- Captured PNG is capped at 1024 px wide and `max_tokens` 384; small targets may have coordinate error
  (see `/tmp/uitars-vision-lab/REPORT.md`). Suggestions never execute actions, so coordinate error is
  evidence quality, not an action risk.
- The model loaded by a previous app process is not tracked as owned after restart (never unload assumed).
- Auto-load requires 12 GiB physical RAM and 5 GiB available memory (free + inactive + speculative +
  purgeable). On this 16 GiB Mac `vm_stat` showed ~5.6 GiB available, so it passes; under heavier load
  it skips with an explicit status and OCR/AX still works. Lower `perception.minAvailableMemoryGB`
  at your own risk or load UI-TARS manually in LM Studio (a pre-existing loaded model is used without
  being marked owned or unloaded).
- First version restricts UI-TARS to the tested local LM Studio path; `loadedStateUnknown` fallback is
  conservative and does not auto-load or infer.

## Verification

- `swift test --filter Perception` covers debounce/min interval, fingerprinting, parser/smart_resize,
  activation policy, cache bounds/TTL/staleness, lifecycle (activation dedupe, target switch generation,
  stop cancellation, inactivity, structured capture diagnostics), latest-only single-flight inference,
  no-action flags, timeout/cloud refusal, loopback error diagnostics, auto-load/ownership/unload safety,
  fake-loopback-server integration with real URLSession client, silent activation, prompt guidance, and
  a controlled proactive-vs-on-demand timing benchmark. Browser DOM tests cover strict tab selection
  (ambiguous/personal/unsupported/URL-narrowed, multiple relays), CDP outline flattening and
  protected-value omission, legacy cache decode backfill, relay discovery refusal before attach,
  failed-capture DOM-only success without frames, debounced browser-event refresh with stale/stop
  invalidation, read-only model probe without capture, OCR/AX fallback on ambiguity/protocol failure,
  and disabled probe skipping. Current: 37 perception tests.
- Timing benchmark (synthetic capture/OCR/UI-TARS delays: OCR 30 ms + model 100 ms, primary work 120 ms):
  proactive query ~2 ms and evidence ready ~162 ms vs on-demand worker wait ~143 ms
  (`PERCEPTION_BENCHMARK` line in test output). Actual numbers depend on OCR/model latency.

## Files

- `Sources/AssistantCore/Perception/` — models/config, debouncer/fingerprint, cache store, parser,
  prompt/loopback LM Studio client/model manager, engine, activation policy, MCP presenter, read-only
  omp browser relay DOM/outline probe.
- `Sources/MacAssistant/PerceptionMonitor.swift` — app service, ScreenCaptureKit single-window capturer,
  AX collector, Vision OCR, wiring.
- `Sources/MacAssistant/LiveView.swift`, `AppModel.swift`, `Companion/TaskCenter.swift`,
  `Companion/CompanionSettingsView.swift`, `AgentSettings.swift` — activation, scope lifecycle, UI.
- `Sources/AssistantMCP/main.swift`, `Sources/AssistantCore/Agent/AgentSession.swift`,
  `Agent/ApprovalPolicy.swift`, `Config/ConfigStore.swift` — MCP tools, prompt, worker events, settings.
- `Tests/AssistantCoreTests/PerceptionTests.swift`, `Tests/AssistantCoreTests/PerceptionDOMTests.swift`.
