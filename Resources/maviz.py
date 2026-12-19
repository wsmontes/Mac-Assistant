"""maviz — make live, interactive pages for Mac Assistant.

Run by the `python_view` tool. Everything here is also usable from a plain script:

    import maviz
    fig = ...                       # matplotlib Figure
    maviz.show(fig)                 # shows it live in the chat
    maviz.show(body, height=420)    # your own HTML/CSS/JS body

Available third-party packages: numpy, pandas, matplotlib, plotly, scipy, PIL,
networkx, sympy, seaborn. Pages run inside the app with inline JS and WebGL and
no network access. `THREE` (three.js r147), `THREE.OrbitControls` and `Plotly`
are injected automatically when the page mentions them, so 3D and Plotly charts
work offline. Links of the form `macassistant-say:text` send a reply to the
assistant when clicked.
"""

from __future__ import annotations

import base64
import html as _html
import io
import json
import os
import sys
import traceback
import uuid

_state: dict = {"html": None, "height": None, "title": None, "summary": None}

# matplotlib defaults that read on both light and dark backgrounds. A script may override them.
try:
    import matplotlib as _matplotlib

    _matplotlib.rcParams.update({
        "text.color": "#8e8e93", "axes.labelcolor": "#8e8e93", "axes.titlecolor": "#8e8e93",
        "xtick.color": "#8e8e93", "ytick.color": "#8e8e93", "axes.edgecolor": "#8e8e93",
        "axes.linewidth": 0.8, "grid.color": "#8e8e9355",
        "figure.facecolor": "none", "axes.facecolor": "none", "savefig.facecolor": "none",
    })
except Exception:
    pass

THEME = """
:root { color-scheme: light dark; --gap: 12px; --radius: 10px; --accent: AccentColor; --muted: color-mix(in srgb, CanvasText 55%, transparent); --line: color-mix(in srgb, CanvasText 14%, transparent); --fill: color-mix(in srgb, CanvasText 6%, transparent); }
* { box-sizing: border-box; }
html, body { margin: 0; min-height: 100%; }
body { font: 13px/1.45 -apple-system, "SF Pro Text", system-ui, sans-serif; color: CanvasText; background: Canvas; padding: 16px; -webkit-font-smoothing: antialiased; }
h1 { font-size: 19px; font-weight: 650; margin: 0 0 4px; } h2 { font-size: 15px; font-weight: 600; margin: 16px 0 8px; } h3 { font-size: 13px; margin: 12px 0 6px; }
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
img, svg, canvas { max-width: 100%; }
.maviz-chart img { width: 100%; height: auto; display: block; }
.maviz-plotly { width: 100%; }
"""


def _libs_for(text: str, extra=()) -> list[str]:
    libs = set(extra or ())
    low = text.lower()
    if "plotly" in low or "maviz-plotly" in low:
        libs.add("plotly")
    if "three" in text or "OrbitControls" in text or "THREE" in text:
        libs.add("three")
    if "OrbitControls" in text:
        libs.add("orbit")
    return sorted(libs)


def page(body: str, *, style: str = "", libs=(), title: str = "") -> str:
    """A full HTML page with the app's light/dark theme and offline JS libraries."""
    used = _libs_for(body + style, libs)
    meta = f'<meta name="maviz-libs" content="{" ".join(used)}">' if used else ""
    return (
        "<!doctype html><html><head><meta charset=\"utf-8\">"
        f"<title>{_html.escape(title)}</title>{meta}"
        f"<style>{THEME}\n{style}</style></head>"
        f"<body>{body}</body></html>"
    )


def html(body: str, *, style: str = "", libs=(), height: int | None = None) -> str:
    """Alias of page(); returns a full HTML document."""
    return page(body, style=style, libs=libs)


def figure(fig=None, *, dpi: int = 144) -> str:
    """Render a matplotlib Figure as crisp inline SVG. Returns an HTML snippet."""
    import matplotlib.pyplot as plt

    if fig is None:
        fig = plt.gcf()
    fig.patch.set_alpha(0)
    buffer = io.StringIO()
    fig.savefig(buffer, format="svg", bbox_inches="tight", transparent=True, dpi=dpi)
    data = base64.b64encode(buffer.getvalue().encode("utf-8")).decode("ascii")
    return f'<div class="maviz-chart"><img alt="chart" src="data:image/svg+xml;base64,{data}"></div>'


mpl = figure


def plotly(fig, *, height: int | None = None, config: dict | None = None) -> str:
    """Render a plotly Figure (or dict with data/layout) as an interactive chart."""
    if hasattr(fig, "to_json"):
        spec = json.loads(fig.to_json())
    else:
        spec = dict(fig)
    spec.setdefault("data", [])
    spec.setdefault("layout", {})
    div_id = "maviz-plot-" + uuid.uuid4().hex[:8]
    h = height or spec.get("layout", {}).get("height") or 380
    clean = dict(config or {})
    clean.setdefault("responsive", True)
    clean.setdefault("displaylogo", False)
    clean.setdefault("modeBarButtonsToRemove", ["lasso2d", "select2d"])
    snapshot = json.dumps(spec, separators=(",", ":"))
    cfg = json.dumps(clean)
    script = f"""
(function () {{
  var spec = {snapshot};
  var div = document.getElementById("{div_id}");
  if (!window.Plotly || !div) {{ div.textContent = "Plotly is not available."; return; }}
  var dark = window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches;
  function paint(isDark) {{
    var layout = Object.assign({{}}, spec.layout);
    layout.paper_bgcolor = "rgba(0,0,0,0)";
    layout.plot_bgcolor = "rgba(0,0,0,0)";
    layout.font = Object.assign({{ color: isDark ? "#e8e8ed" : "#1c1c1e" }}, layout.font || {{}});
    if (!layout.colorway || !layout.colorway.length) {{
      layout.colorway = isDark
        ? ["#5e9eff", "#ff9f0a", "#30d158", "#ff453a", "#bf5af2", "#64d2ff", "#ffd60a"]
        : ["#007aff", "#ff9500", "#34c759", "#ff3b30", "#af52de", "#32ade6", "#ffcc00"];
    }}
    Plotly.newPlot(div, spec.data, layout, {cfg});
    div.style.height = "{h}px";
    Plotly.Plots.resize(div);
  }}
  paint(dark);
  if (window.matchMedia) {{
    var media = window.matchMedia("(prefers-color-scheme: dark)");
    var toggle = function (e) {{ paint(e.matches); }};
    if (media.addEventListener) media.addEventListener("change", toggle);
  }}
  window.addEventListener("resize", function () {{ if (window.Plotly) Plotly.Plots.resize(div); }});
}})();
"""
    return f'<div class="maviz-plotly" id="{div_id}" style="width:100%;height:{h}px"></div><script>{script}</script>'


def table(data, *, index: bool = False, max_rows: int = 200) -> str:
    """An HTML table from a pandas DataFrame, Series, dict or list of rows."""
    try:
        import pandas as pd

        frame = data if isinstance(data, pd.DataFrame) else pd.DataFrame(data)
        return frame.head(max_rows).to_html(index=index, border=0, escape=True)
    except Exception:
        return "<pre>" + _html.escape(str(data)) + "</pre>"


def show(content=None, *, body: str | None = None, style: str = "", libs=(), title: str | None = None,
         height: int | None = None, summary: str | None = None) -> None:
    """Set what is shown in the chat.

    content may be: a matplotlib Figure, a plotly Figure/dict, an HTML string
    (snippet or full document), or None when giving `body`.
    """
    if body is not None:
        doc = page(body, style=style, libs=libs, title=title or "")
    elif isinstance(content, str):
        doc = content
        if libs or style:
            doc = _add_page_extras(doc, style=style, libs=libs)
    elif content is None:
        raise ValueError("show() needs content or body.")
    elif hasattr(content, "to_json") or (isinstance(content, dict) and ("data" in content or "layout" in content)):
        doc = page(plotly(content, height=height), title=title or "")
    elif type(content).__module__.startswith("matplotlib"):
        doc = page(figure(content), title=title or "")
    else:
        raise TypeError(f"show() does not know how to draw {type(content).__name__}.")
    _state.update(html=doc, height=height, title=title, summary=summary)


def _add_page_extras(doc: str, *, style: str = "", libs=()) -> str:
    """Add libs meta and style to an HTML document or wrap a snippet."""
    low = doc.lower()
    if "<html" not in low and "<body" not in low and "<!doctype" not in low:
        return page(doc, style=style, libs=libs)
    extras = ""
    if style:
        extras += f"<style>{style}</style>"
    used = _libs_for(doc + style, libs)
    if used and 'name="maviz-libs"' not in doc:
        extras = f'<meta name="maviz-libs" content="{" ".join(used)}">' + extras
    if not extras:
        return doc
    for mark in ("<head>", "<HEAD>"):
        if mark in doc:
            return doc.replace(mark, mark + extras, 1)
    return extras + doc


def _run(script_path: str) -> int:
    with open(script_path, "r", encoding="utf-8") as handle:
        source = handle.read()
    module = sys.modules[__name__]
    # "import maviz" inside the program must find this same module, not a second copy.
    sys.modules["maviz"] = module
    scope = {"__name__": "__main__", "__file__": script_path, "maviz": module, "show": show}
    try:
        exec(compile(source, script_path, "exec"), scope)
    except SystemExit as stop:
        if stop.code not in (None, 0):
            return int(stop.code or 1)
    except Exception:
        traceback.print_exc()
        return 1
    target = os.environ.get("ASSISTANT_VIEW_OUT")
    if target:
        payload = dict(_state)
        with open(target, "w", encoding="utf-8") as handle:
            json.dump(payload, handle)
    return 0


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("usage: maviz.py script.py", file=sys.stderr)
        sys.exit(2)
    sys.exit(_run(sys.argv[1]))
