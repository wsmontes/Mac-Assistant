import Foundation

/// What the agent reads to build extensions. Written to EXTENSIONS.md in the extensions folder.
public enum ExtensionDocs {
    public static let theme = #"""
    :root { color-scheme: light dark; --gap: 12px; --radius: 10px; --accent: AccentColor; --muted: color-mix(in srgb, CanvasText 55%, transparent); --line: color-mix(in srgb, CanvasText 14%, transparent); --fill: color-mix(in srgb, CanvasText 6%, transparent); }
    * { box-sizing: border-box; }
    html, body { margin: 0; height: 100%; }
    body { font: 13px/1.45 -apple-system, "SF Pro Text", system-ui, sans-serif; color: CanvasText; background: Canvas; padding: 20px; -webkit-font-smoothing: antialiased; }
    h1 { font-size: 20px; font-weight: 650; margin: 0 0 4px; } h2 { font-size: 15px; font-weight: 600; margin: 20px 0 8px; } h3 { font-size: 13px; margin: 14px 0 6px; }
    p { margin: 0 0 var(--gap); } a { color: var(--accent); text-decoration: none; } a:hover { text-decoration: underline; }
    .muted { color: var(--muted); } .small { font-size: 11px; } .mono { font-family: ui-monospace, "SF Mono", monospace; }
    .stack { display: flex; flex-direction: column; gap: var(--gap); } .row { display: flex; align-items: center; gap: 8px; } .spacer { flex: 1; } .wrap { flex-wrap: wrap; }
    .card { background: var(--fill); border: 1px solid var(--line); border-radius: var(--radius); padding: 12px 14px; }
    button, .btn { font: inherit; color: CanvasText; background: var(--fill); border: 1px solid var(--line); border-radius: 7px; padding: 4px 12px; cursor: default; }
    button:hover { background: color-mix(in srgb, CanvasText 10%, transparent); } button:active { background: color-mix(in srgb, CanvasText 16%, transparent); }
    button.primary { background: var(--accent); border-color: transparent; color: white; } button:disabled { opacity: .45; }
    input, textarea, select { font: inherit; color: CanvasText; background: Canvas; border: 1px solid var(--line); border-radius: 7px; padding: 5px 9px; outline: none; }
    input:focus, textarea:focus, select:focus { border-color: var(--accent); box-shadow: 0 0 0 3px color-mix(in srgb, var(--accent) 25%, transparent); }
    textarea { width: 100%; resize: vertical; }
    table { width: 100%; border-collapse: collapse; } th { text-align: left; font-weight: 600; color: var(--muted); font-size: 11px; } th, td { padding: 6px 8px; border-bottom: 1px solid var(--line); }
    hr { border: 0; border-top: 1px solid var(--line); margin: 16px 0; }
    ul.list { list-style: none; margin: 0; padding: 0; } ul.list li { padding: 8px 4px; border-bottom: 1px solid var(--line); }
    .badge { font-size: 11px; padding: 1px 8px; border-radius: 99px; background: var(--fill); border: 1px solid var(--line); }
    """#

    public static let guide = #"""
    # Building Mac Assistant extensions

    An extension adds windows (small web apps) and tools (scripts) to Mac Assistant. You build one by writing
    files in a folder. The app notices the files, reloads open windows on every save and records each change in git,
    so the user can always undo it.

    Location: the folder this file is in. One subfolder per extension. The folder name is the extension id.

    ## Workflow

    1. `extension_create` with an id, a name and a description. It writes a working starter.
    2. Edit the files with your normal file tools. Keep everything inside the extension's folder.
    3. `extension_validate` and fix every problem it lists.
    4. `extension_open_window` to show it to the user. Edit and save again to see changes live.
    5. Tell the user what you built, which permissions it asks for and why.

    If a change goes wrong, `extension_history` lists versions and `extension_revert` restores one.

    ## manifest.json

    Validated against `extension.schema.json` (next to this file). Minimal:

    ```json
    {
      "schema": 1,
      "id": "notes-board",
      "name": "Notes Board",
      "version": "1.0.0",
      "description": "Quick notes I can search.",
      "icon": "note.text",
      "permissions": { "folders": ["~/Documents/Notes"] },
      "windows": [{ "id": "main", "title": "Notes Board", "entry": "index.html", "width": 720, "height": 520 }],
      "tools": [{ "name": "count_words", "description": "Count words in a text.", "command": ["python3", "count.py"] }]
    }
    ```

    Permissions are shown to the user, who approves them once. Ask for the least you need:
    - `folders`: specific folders (never `/`, `~` or the whole home). A window can also ask the user to pick a folder at run time with `assistant.fs.pickFolder()`, which needs no declaration.
    - `network`: hostnames over https. Nothing else can be reached.
    - `scripts`: true if the extension has tools.
    - `notifications`: true to use `assistant.notify`.

    ## Windows

    An HTML file shown in a native window. Start from this and keep the theme, which matches macOS and follows dark mode:

    ```html
    <!doctype html>
    <meta charset="utf-8">
    <link rel="stylesheet" href="macassistant-ext://_system/theme.css">
    <title>Notes Board</title>
    <body>
      <div class="stack">
        <h1>Notes Board</h1>
        <div class="row"><input id="q" placeholder="Search"><span class="spacer"></span><button class="primary" id="add">Add</button></div>
        <div class="card" id="list"></div>
      </div>
      <script>
        // your code
      </script>
    </body>
    ```

    Rules of the sandbox:
    - Load only files from the extension folder, with relative paths. No CDNs, no remote scripts, fonts or images.
    - Inline `<script>` and `<style>` are fine, and so are `type="module"` scripts from the folder.
    - `fetch()` to the internet does not work. Use `assistant.http.fetch`.
    - Design like a Mac app: system font, generous spacing, one accent color, no heavy decoration. Use the theme classes: `stack`, `row`, `spacer`, `card`, `muted`, `small`, `mono`, `badge`, `primary` on a button, `list`.

    ## The `assistant` object in windows

    Every method returns a Promise.

    | Call | What it does |
    |---|---|
    | `assistant.storage.get(key)` / `set(key, value)` / `remove(key)` / `keys()` | Private JSON storage for this extension. Values are any JSON. |
    | `assistant.fs.pickFolder()` | Asks the user to choose a folder. Returns its path or null. Access to it lasts while the window is open. |
    | `assistant.fs.list(path)` | `[{name, isDirectory, size}]` |
    | `assistant.fs.readText(path)` / `writeText(path, text)` | UTF-8 files, only inside an approved or picked folder. |
    | `assistant.http.fetch(url, {method, headers, body})` | Returns `{status, headers, body}` (text). https only, hosts listed in `permissions.network`. |
    | `assistant.tools.run(name, input)` | Runs one of this extension's tools and returns its JSON. Needs `permissions.scripts`. |
    | `assistant.notify(title, body)` | System notification. Needs `permissions.notifications`. |
    | `assistant.window.setTitle(text)` / `close()` | The window itself. |

    A failed call rejects with an Error whose message says why. Show it to the user instead of failing silently.

    ## Tools

    A tool is a program in the extension folder. Mac Assistant runs `command` inside the folder, writes the input
    JSON to stdin and reads one JSON value from stdout (plain text is wrapped as `{"text": ...}`). A non-zero exit
    is an error and stderr is the message. Any language installed on the Mac works. The agent can call a tool with
    `extension_run_tool`, and a window with `assistant.tools.run`. Environment variables:
    `ASSISTANT_EXTENSION_DIR` and `ASSISTANT_DATA_DIR` (a folder that survives updates).

    ```python
    import json, sys
    data = json.load(sys.stdin)
    print(json.dumps({"words": len(data.get("text", "").split())}))
    ```

    ## Automations

    An automation is a batch pipeline declared in the manifest under `automations`. It calls tools in order, once, or once for
    every file in a folder and its subfolders. The user starts it, or you do with `automation_run`. Everything is JSON:
    tools read and write JSON, inputs are described with JSON Schema, and the definition itself is validated by `extension.schema.json`.

    ```json
    "automations": [{
      "id": "count-notes",
      "name": "Count words in notes",
      "inputSchema": { "type": "object", "required": ["folder"], "properties": { "folder": { "type": "string" } } },
      "batch": { "folder": "{{input.folder}}", "extensions": ["txt", "md"] },
      "steps": [{ "id": "count", "tool": "count_words", "input": { "path": "{{item.path}}" } }]
    }]
    ```

    Placeholders in step inputs: `{{input.x}}` (what the run was started with), `{{item.path}}`, `{{item.name}}`, `{{item.stem}}`,
    `{{item.extension}}`, `{{item.folder}}` (batch only) and `{{steps.ID.field}}` (output of an earlier step). A value that is only
    one placeholder keeps its JSON type. A step may call another extension's tool as `other-id/tool`. A failing step stops that
    pass unless `continueOnError` is true; other files still run. Automations need `permissions.scripts`. Because tools can be written
    in any language, an automation can do anything a script can, so write the tool, then the automation, and tell the user what it touches.

    ## Good practice

    - One clear purpose per extension. Prefer several small ones to one large one.
    - Never write secrets into files. Ask the user for keys in the window and use `assistant.storage`.
    - Handle empty states and errors in the UI.
    - Do not delete or overwrite the user's files unless they asked. Say what you changed.
    """#
}
