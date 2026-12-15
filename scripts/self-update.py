#!/usr/bin/python3
"""Mac Assistant rebuilds, replaces and restarts itself, without losing its macOS permissions.

  self-update.py start --reason "why" [--then "what to do once the new version is running"]
  self-update.py status | history
  self-update.py rollback [--reason "why"]

`start` returns at once; a detached process does the work and records every phase in status.json:

  preflight  one update at a time, enough disk, the signing certificate is there
  snapshot   the exact source (untracked files too) is saved as git ref refs/self-update/<id>; branch and index untouched
  test       swift test
  build      scripts/package.sh into a staging folder. The running app is not touched
  verify     the new app must satisfy the installed app's own signing requirement. macOS ties every permission to that
             requirement, so a build that passes keeps them and a build that fails is never installed
  waiting    until no task is running, because restarting would interrupt it
  swap       rename, relaunch in the background
  health     process alive, bridge answering, tools listed, databases intact. Otherwise the previous version comes back

A failure before `swap` leaves the running app exactly as it was. The outcome goes to the user as a notification and to the
assistant as a background task: the `--then` instruction after a success, the error after a failure (at most MAX_REPAIRS in
a row, so a broken change cannot loop). Source is never reverted automatically; the status names the ref to restore from.

Standard library only: it has to work when the app does not. It ships inside the app (Contents/Resources), so the copy that
runs always comes from a version that already passed its own health check.
"""
import argparse
import fcntl
import json
import os
import plistlib
import re
import shutil
import signal
import sqlite3
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

HOME = Path.home()
SUPPORT = Path(os.environ.get("MA_SUPPORT", HOME / "Library/Application Support/MacAssistant"))
# Beside the support folder, not inside it: anything that copies or syncs the app's data must not carry app builds along.
STORE = Path(os.environ.get("MA_UPDATES", HOME / "Library/Application Support/MacAssistantUpdates"))
STATUS, HISTORY, LOCK = STORE / "status.json", STORE / "history.jsonl", STORE / "lock"
VERSIONS = STORE / "versions"
EXECUTABLE = "MacAssistant"
MIN_FREE_GB = float(os.environ.get("MA_MIN_FREE_GB", "4"))
IDLE_TIMEOUT = int(os.environ.get("MA_IDLE_TIMEOUT", "1800"))
HEALTH_TIMEOUT = int(os.environ.get("MA_HEALTH_TIMEOUT", "60"))
STABLE_SECONDS = int(os.environ.get("MA_STABLE_SECONDS", "10"))
KEEP_VERSIONS = 2
MAX_REPAIRS = 2
REQUIRED_TOOLS = {"self_update", "config_get", "memory_recall"}
DATABASES = ("Memory.sqlite", "Tasks.sqlite")
LSREGISTER = ("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")


class Failure(Exception):
    """An expected stop. The message is shown to the user and to the assistant."""


def now():
    return time.strftime("%Y-%m-%dT%H:%M:%S%z")


def run(command, timeout=60, **options):
    return subprocess.run([str(c) for c in command], capture_output=True, text=True, errors="replace",
                          timeout=timeout, **options)


def write_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + ".tmp")
    temporary.write_text(json.dumps(value, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    os.replace(temporary, path)


def read_status():
    try:
        return json.loads(STATUS.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def history():
    entries = []
    try:
        for line in HISTORY.read_text(encoding="utf-8").splitlines():
            try:
                entries.append(json.loads(line))
            except ValueError:
                pass
    except OSError:
        pass
    return entries


def alive(pid):
    try:
        os.kill(int(pid), 0)
        return True
    except (OSError, TypeError, ValueError):
        return False


# --- Where things are ---------------------------------------------------------------------------------------------------

def installed_app():
    """The app the bridge link points to. The app refreshes that link at every launch, so it follows the app if it moves."""
    if os.environ.get("MA_APP"):
        return Path(os.environ["MA_APP"])
    link = SUPPORT / "bin/assistant-mcp"
    try:
        app = Path(os.readlink(link)).parents[2]
    except (OSError, IndexError):
        app = None
    for candidate in filter(None, [app, Path("/Applications/MacAssistant.app"), HOME / "Applications/MacAssistant.app"]):
        if candidate.suffix == ".app" and (candidate / "Contents/MacOS" / EXECUTABLE).exists():
            return candidate
    raise Failure("The installed Mac Assistant was not found. Open it once and try again.")


def source_repo(app):
    if os.environ.get("MA_REPO"):
        return Path(os.environ["MA_REPO"])
    candidates = []
    try:
        candidates.append(Path((app / "Contents/Resources/source-repo.txt").read_text(encoding="utf-8").strip()))
    except OSError:
        pass
    candidates += [Path(__file__).resolve().parent.parent, app.parent.parent]
    for path in candidates:
        if (path / "scripts/package.sh").is_file() and (path / ".git").exists():
            return path
    raise Failure("The source code of Mac Assistant was not found, so it cannot be rebuilt. If this copy came from a download, update it with: "
                  "curl -fsSL https://raw.githubusercontent.com/wsmontes/Mac-Assistant/main/install.sh | bash")


def app_pids(app):
    # The full path, so another copy of the app is never mistaken for the installed one.
    executable = str(app / "Contents/MacOS" / EXECUTABLE)
    pids = []
    for line in run(["/bin/ps", "-axo", "pid=,command="]).stdout.splitlines():
        pid, _, command = line.strip().partition(" ")
        command = command.strip()
        if command == executable or command.startswith(executable + " "):
            pids.append(int(pid))
    return pids


# --- Signing ------------------------------------------------------------------------------------------------------------

def requirement(app):
    result = run(["/usr/bin/codesign", "-d", "-r-", app])
    match = re.search(r"designated => (.+)", result.stdout + result.stderr)
    text = match.group(1).strip() if match else ""
    if not text or text.startswith("cdhash"):
        raise Failure(f"{app} is signed ad hoc, so macOS forgets its permissions at every build. "
                      "Sign it once with the Apple Development certificate (scripts/package.sh).")
    return text


def identity(app):
    """The certificate that signed the app. A new build must use the same one, not just any valid certificate."""
    match = re.search(r"^Authority=(.+)$", run(["/usr/bin/codesign", "-dvv", app]).stderr, re.M)
    if not match:
        raise Failure("The certificate that signed the installed app could not be read.")
    name = match.group(1)
    if f'"{name}"' not in run(["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"]).stdout:
        raise Failure(f'The certificate "{name}" is missing or expired. Building with another one would reset every permission.')
    return name


def verify_signature(app, expected):
    checked = run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], timeout=300)
    if checked.returncode:
        raise Failure("The new app's signature is broken: " + checked.stderr.strip()[-400:])
    matched = run(["/usr/bin/codesign", "--verify", "-R=" + expected, app], timeout=300)
    if matched.returncode:
        raise Failure("The new app does not match the installed app's signing identity, so macOS would ask for every "
                      "permission again. Not installed.")


# --- Checks -------------------------------------------------------------------------------------------------------------

def bridge_call(method, params=None, timeout=5):
    info = json.loads((SUPPORT / "bridge.json").read_text(encoding="utf-8"))
    if not re.match(r"^http://(127\.0\.0\.1|localhost):\d+/", info["url"]):
        raise Failure("bridge.json does not point to this Mac.")
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}}).encode()
    request = urllib.request.Request(info["url"], data=body, method="POST", headers={
        "Authorization": "Bearer " + info["token"], "Content-Type": "application/json"})
    # No proxy: this is a loopback address, and the token must not leave the Mac.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(request, timeout=timeout) as response:
        reply = json.loads(response.read().decode())
    if "result" not in reply:
        raise Failure(f"The bridge refused {method}.")
    return reply["result"]


def check_tools(app, required=REQUIRED_TOOLS):
    helper = app / "Contents/MacOS/assistant-mcp"
    lines = [{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}},
             {"jsonrpc": "2.0", "id": 2, "method": "tools/list"}]
    try:
        result = run([helper], timeout=30, input="".join(json.dumps(line) + "\n" for line in lines))
    except (OSError, subprocess.TimeoutExpired) as error:
        raise Failure(f"The new tool server does not start: {error}")
    names = set()
    for line in result.stdout.splitlines():
        try:
            message = json.loads(line)
        except ValueError:
            continue
        if message.get("id") == 2:
            names = {tool.get("name") for tool in message.get("result", {}).get("tools", [])}
    missing = required - names
    if missing:
        raise Failure("The new tool server is missing: " + ", ".join(sorted(missing)))


def database_rows(path):
    """Total rows, or None when there is no such database. Raises when it is damaged."""
    if not path.exists():
        return None
    connection = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=10)
    try:
        if connection.execute("PRAGMA quick_check").fetchone()[0] != "ok":
            raise sqlite3.DatabaseError(f"{path.name} is damaged")
        tables = [r[0] for r in connection.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")]
        return sum(connection.execute(f'SELECT count(*) FROM "{t}"').fetchone()[0] for t in tables)
    finally:
        connection.close()


def backup_databases(folder):
    folder.mkdir(parents=True, exist_ok=True)
    for name in DATABASES:
        if not (SUPPORT / name).exists():
            continue
        source = sqlite3.connect(f"file:{SUPPORT / name}?mode=ro", uri=True, timeout=10)
        target = sqlite3.connect(folder / name)
        with target:
            source.backup(target)
        source.close()
        target.close()


def restore_damaged_databases(folder):
    """Only a database the new version damaged is replaced. A healthy one keeps whatever was saved meanwhile."""
    restored = []
    for name in DATABASES:
        if not (folder / name).exists():
            continue
        try:
            healthy = database_rows(SUPPORT / name) is not None
        except sqlite3.Error:
            healthy = False
        if not healthy:
            for suffix in ("-wal", "-shm"):
                (SUPPORT / (name + suffix)).unlink(missing_ok=True)
            shutil.copy2(folder / name, SUPPORT / name)
            restored.append(name)
    return restored


def running_tasks():
    path = SUPPORT / "Tasks.sqlite"
    if not path.exists():
        return 0
    connection = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=10)
    try:
        return connection.execute("SELECT count(*) FROM tasks WHERE state='running'").fetchone()[0]
    finally:
        connection.close()


def activity_size():
    try:
        return (SUPPORT / "Activity.jsonl").stat().st_size
    except OSError:
        return 0


def turn_finished_since(offset):
    try:
        with open(SUPPORT / "Activity.jsonl", "rb") as log:
            size = log.seek(0, os.SEEK_END)
            log.seek(offset if size >= offset else 0)
            return any(re.search(rb'"kind"\s*:\s*"finished"', line) for line in log)
    except OSError:
        return False


# --- Starting and stopping ----------------------------------------------------------------------------------------------

def stop_app(app):
    for sent, patience in ((signal.SIGTERM, 20), (signal.SIGKILL, 5)):
        for pid in app_pids(app):
            try:
                os.kill(pid, sent)
            except ProcessLookupError:
                pass
        deadline = time.time() + patience
        while time.time() < deadline:
            if not app_pids(app):
                return
            time.sleep(0.3)
    raise Failure("The running app did not close.")


def open_app(app):
    # Through Launch Services, never as our child: macOS must see the app as responsible for itself.
    environment = {k: v for k, v in os.environ.items() if not k.startswith("MA_")}
    result = run(["/usr/bin/open", "-g", app], timeout=60, env=environment)
    if result.returncode:
        raise Failure("macOS could not open the app: " + result.stderr.strip())


def wait_healthy(app, rows_before, required=REQUIRED_TOOLS):
    deadline = time.time() + HEALTH_TIMEOUT
    problem, healthy_since, healthy_pid = "it never started", None, None
    while time.time() < deadline or healthy_since:
        pids = app_pids(app)
        if not pids:
            if healthy_since:
                raise Failure("The new version closed right after starting.")
            problem = "it is not running"
        else:
            try:
                bridge_call("ping")
                if healthy_pid != pids[0]:
                    healthy_since, healthy_pid = time.time(), pids[0]
            except (OSError, ValueError, KeyError, Failure) as error:
                problem, healthy_since, healthy_pid = f"its bridge does not answer ({error})", None, None
                if time.time() >= deadline:
                    break
        if healthy_since and time.time() - healthy_since >= STABLE_SECONDS:
            check_tools(app, required)
            for name, before in rows_before.items():
                try:
                    after = database_rows(SUPPORT / name)
                except sqlite3.Error as error:
                    raise Failure(f"The new version damaged {name}: {error}")
                if before and not after:
                    raise Failure(f"The new version emptied {name}.")
            return healthy_pid
        time.sleep(0.5)
    raise Failure(f"The new version did not pass the health check: {problem}.")


# --- The update ---------------------------------------------------------------------------------------------------------

class Update:
    def __init__(self, identifier, action, reason, then, immediate):
        self.folder = STORE / "runs" / identifier
        self.log = self.folder / "update.log"
        self.activity_offset = activity_size()
        self.immediate = immediate
        self.then = then
        self.state = {"id": identifier, "action": action, "reason": reason, "phase": "starting", "outcome": "working",
                      "pid": os.getpid(), "started": now(), "log": str(self.log)}

    def phase(self, name, **details):
        self.state.update(phase=name, updated=now(), **details)
        write_json(STATUS, self.state)
        with open(self.log, "a", encoding="utf-8") as log:
            log.write(f"[{now()}] {name} {json.dumps(details, ensure_ascii=False) if details else ''}\n")

    def execute(self, command, timeout, problem, **environment):
        path = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        with open(self.log, "a", encoding="utf-8") as log:
            process = subprocess.Popen([str(c) for c in command], cwd=self.repo, stdin=subprocess.DEVNULL, stdout=log,
                                       stderr=log, start_new_session=True,
                                       env={**os.environ, "PATH": ":".join(path), **environment})
            try:
                code = process.wait(timeout)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
                raise Failure(f"{problem}: no result after {timeout // 60} minutes.")
        if code:
            raise Failure(f"{problem}.")

    def source_tree(self):
        """The whole source as a git tree, through a throwaway index: the user's index, branch and files stay as they are."""
        index = self.folder / "index"
        index.unlink(missing_ok=True)
        environment = {**os.environ, "GIT_INDEX_FILE": str(index)}
        for command in (["read-tree", "HEAD"], ["add", "-A"], ["write-tree"]):
            result = run(["/usr/bin/git", "-C", self.repo, *command], timeout=120, env=environment)
            if result.returncode:
                raise Failure("The source could not be saved: " + result.stderr.strip()[-300:])
        index.unlink(missing_ok=True)
        return result.stdout.strip()

    def snapshot(self):
        tree = self.source_tree()
        person = {f"GIT_{role}_{field}": value for role in ("AUTHOR", "COMMITTER")
                  for field, value in (("NAME", "Mac Assistant"), ("EMAIL", "self-update@localhost"))}
        commit = run(["/usr/bin/git", "-C", self.repo, "commit-tree", tree, "-p", "HEAD", "-m",
                      f"Self-update {self.state['id']}: {self.state['reason']}"], env={**os.environ, **person})
        reference = f"refs/self-update/{self.state['id']}"
        if commit.returncode or run(["/usr/bin/git", "-C", self.repo, "update-ref", reference, commit.stdout.strip()]).returncode:
            raise Failure("The source could not be saved in git: " + commit.stderr.strip()[-300:])
        return tree, reference

    def build(self):
        self.repo = source_repo(self.app)
        free = shutil.disk_usage(STORE).free / 1e9
        if free < MIN_FREE_GB:
            raise Failure(f"Only {free:.1f} GB free on the disk; an update needs {MIN_FREE_GB:.0f} GB. Free some space first. "
                          "Nothing was changed.")
        expected, certificate = requirement(self.app), identity(self.app)
        self.phase("snapshot", repo=str(self.repo), app=str(self.app))
        tree, reference = self.snapshot()
        self.phase("test", source=reference)
        self.execute(["/usr/bin/swift", "test"], 1800, "The tests failed")
        self.phase("build")
        staged = self.folder / "staging" / self.app.name
        self.execute(["/bin/bash", "scripts/package.sh", "--no-dmg"], 3600, "The build failed", APP_OUT=str(staged),
                     MODELS_FROM=str(self.app / "Contents/Resources/Models"), SIGN_IDENTITY=certificate)
        self.phase("verify")
        if self.source_tree() != tree:
            raise Failure("The source changed while it was being built. Finish the edits, then start the update again.")
        self.verify(staged, expected)
        return staged

    def verify(self, staged, expected):
        def bundle_id(app):
            with open(app / "Contents/Info.plist", "rb") as plist:
                return plistlib.load(plist).get("CFBundleIdentifier")
        if bundle_id(staged) != bundle_id(self.app):
            raise Failure("The new app has another bundle identifier, so macOS would treat it as a different app. Not installed.")
        verify_signature(staged, expected)
        check_tools(staged)

    def wait_until_idle(self):
        """The turn that asked for the update has to end first, or the assistant would cut off its own answer."""
        self.phase("waiting")
        deadline = time.time() + IDLE_TIMEOUT
        while time.time() < deadline:
            if running_tasks() == 0 and (self.immediate or not app_pids(self.app) or turn_finished_since(self.activity_offset)):
                time.sleep(0 if self.immediate else 3)
                if running_tasks() == 0:
                    return
            time.sleep(1)
        raise Failure("Mac Assistant stayed busy, so the new version was not installed. Start the update again when it is free.")

    def swap(self, staged):
        previous = VERSIONS / self.state["id"]
        previous.mkdir(parents=True, exist_ok=True)
        rows = {name: database_rows(SUPPORT / name) for name in DATABASES}
        expected = requirement(self.app)
        stopped = moved = installed = False
        try:
            self.phase("swap")
            stop_app(self.app)
            stopped = True
            backup_databases(previous / "data")
            # Kept without the .app suffix: Launch Services would otherwise offer the old copy for macassistant:// links.
            os.rename(self.app, previous / "bundle")
            moved = True
            os.rename(staged, self.app)
            installed = True
            run([LSREGISTER, "-f", self.app])
            self.phase("health")
            open_app(self.app)
            # An earlier version may predate this updater; going back to it is still allowed.
            required = REQUIRED_TOOLS - {"self_update"} if self.state["action"] == "rollback" else REQUIRED_TOOLS
            pid = wait_healthy(self.app, rows, required)
            verify_signature(self.app, expected)
        except Exception as error:
            if stopped:
                self.phase("rollback", error=str(error))
                self.restore(previous, moved, installed)
            raise
        write_json(previous / "info.json", {"replaced": now(), "by": self.state["id"], "reason": self.state["reason"]})
        self.phase("done", outcome="installed", new_pid=pid)

    def restore(self, previous, moved, installed):
        if installed:
            stop_app(self.app)
            os.rename(self.app, self.folder / "failed-bundle")
        if moved:
            os.rename(previous / "bundle", self.app)
        restored = restore_damaged_databases(previous / "data")
        run([LSREGISTER, "-f", self.app])
        open_app(self.app)
        deadline = time.time() + HEALTH_TIMEOUT
        while time.time() < deadline:
            try:
                if app_pids(self.app):
                    bridge_call("ping")
                    break
            except (OSError, ValueError, KeyError, Failure):
                pass
            time.sleep(0.5)
        else:
            raise Failure("The previous version was put back but does not answer. Open Mac Assistant by hand.")
        self.state.update(rolled_back=True, databases_restored=restored)
        shutil.rmtree(previous, ignore_errors=True)

    def go_back(self):
        kept = [v for v in sorted(VERSIONS.glob("*")) if (v / "bundle").is_dir()]
        if not kept:
            raise Failure("There is no earlier version to go back to.")
        expected, source = requirement(self.app), kept[-1]
        verify_signature(source / "bundle", expected)
        self.state["restoring"] = source.name
        staged = self.folder / "staging" / self.app.name
        staged.parent.mkdir(parents=True, exist_ok=True)
        copied = run(["/bin/cp", "-Rc", source / "bundle", staged], timeout=600)
        if copied.returncode:
            raise Failure("The earlier version could not be copied: " + copied.stderr.strip()[-300:])
        return staged, source

    def perform(self):
        try:
            self.phase("preflight")
            self.app = installed_app()
            used = None
            if self.state["action"] == "rollback":
                staged, used = self.go_back()
            else:
                staged = self.build()
            self.wait_until_idle()
            self.swap(staged)
            if used:
                shutil.rmtree(used, ignore_errors=True)
        except Exception as error:
            message = str(error) if isinstance(error, Failure) else f"{type(error).__name__}: {error}"
            self.phase(self.state["phase"], outcome="rolled_back" if self.state.get("rolled_back") else "failed", error=message)
        self.finish()

    def finish(self):
        self.state["finished"] = now()
        write_json(STATUS, self.state)
        with open(HISTORY, "a", encoding="utf-8") as log:
            log.write(json.dumps(self.state, ensure_ascii=False) + "\n")
        shutil.rmtree(self.folder / "staging", ignore_errors=True)
        shutil.rmtree(self.folder / "failed-bundle", ignore_errors=True)
        for old in sorted(VERSIONS.glob("*"))[:-KEEP_VERSIONS]:
            shutil.rmtree(old, ignore_errors=True)
        for old in sorted((STORE / "runs").glob("*"))[:-10]:
            shutil.rmtree(old, ignore_errors=True)
        try:
            self.report()
        except (OSError, ValueError, KeyError, Failure) as error:
            with open(self.log, "a", encoding="utf-8") as log:
                log.write(f"[{now()}] report not delivered: {error}\n")

    def report(self):
        installed = self.state["outcome"] == "installed"
        body = {"installed": f"New version running: {self.state['reason']}",
                "rolled_back": f"The new version had a problem and the previous one is back. {self.state.get('error', '')}",
                "failed": f"Not updated; nothing changed in the app. {self.state.get('error', '')}"}[self.state["outcome"]]
        bridge_call("tools/call", {"name": "notify", "arguments": {"title": "Mac Assistant update", "body": body}})
        if installed and self.then:
            prompt = f"[self-update {self.state['id']}] The new version is installed and healthy. Continue with: {self.then}"
        elif not installed and self.state["action"] == "update" and self.failures_in_a_row() <= MAX_REPAIRS:
            prompt = (f"[self-update {self.state['id']}] The update you started ({self.state['reason']}) stopped at "
                      f"'{self.state['phase']}': {self.state.get('error', '')} The app is running its previous version. Read the "
                      f"end of {self.log}. If your change caused it, fix the source and call self_update start again. If it "
                      "needs the user (disk space, certificate), tell them in one sentence and stop.")
        else:
            return
        bridge_call("tools/call", {"name": "ask", "arguments": {
            "prompt": prompt, "from": "self-update", "title": "Continue after update" if installed else "Fix failed update"}})

    @staticmethod
    def failures_in_a_row():
        count = 0
        for entry in reversed(history()):
            if entry.get("action") != "update":
                continue
            if entry.get("outcome") == "installed":
                break
            count += 1
        return count


def current():
    status = read_status()
    if status.get("outcome") == "working" and not alive(status.get("pid")):
        status.update(outcome="interrupted", error="The updater stopped before finishing. Check that the app opens, then start again.")
    if status.get("outcome") in ("failed", "rolled_back") and status.get("log"):
        try:
            status["log_tail"] = Path(status["log"]).read_text(encoding="utf-8", errors="replace")[-3000:]
        except OSError:
            pass
    return status or {"outcome": "none", "note": "No update has run yet."}


def start(arguments, action):
    STORE.mkdir(parents=True, exist_ok=True)
    lock = open(LOCK, "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise Failure("An update is already in progress. Use status to follow it.")
    identifier = time.strftime("%Y%m%d-%H%M%S") + f"-{os.getpid()}"
    folder = STORE / "runs" / identifier
    folder.mkdir(parents=True)
    if os.fork():
        # The child holds the same lock, and keeps it after this process ends.
        return {"started": True, "id": identifier, "status_file": str(STATUS),
                "next": "It tests and builds in the background. End your turn now: the app restarts only once you are idle, and "
                        "the outcome reaches you as a new task. Do not wait, poll or edit the source meanwhile."}
    os.setsid()
    if os.fork():
        os._exit(0)
    os.chdir("/")
    null, log = os.open(os.devnull, os.O_RDONLY), os.open(folder / "update.log", os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    for source, target in ((null, 0), (log, 1), (log, 2)):
        os.dup2(source, target)
    try:
        Update(identifier, action, arguments.reason, getattr(arguments, "then", ""), arguments.now).perform()
    finally:
        os._exit(0)


def main():
    parser = argparse.ArgumentParser(description="Rebuild, replace and restart Mac Assistant, keeping its permissions.")
    commands = parser.add_subparsers(dest="command", required=True)
    begin = commands.add_parser("start")
    begin.add_argument("--reason", required=True)
    begin.add_argument("--then", default="")
    back = commands.add_parser("rollback")
    back.add_argument("--reason", default="Go back to the previous version")
    for command in (begin, back):
        command.add_argument("--now", action="store_true", help="do not wait for the current conversation turn to end")
    commands.add_parser("status")
    commands.add_parser("history")
    arguments = parser.parse_args()
    try:
        if arguments.command == "status":
            result = current()
        elif arguments.command == "history":
            result = history()[-20:]
        else:
            result = start(arguments, "update" if arguments.command == "start" else "rollback")
    except Failure as failure:
        print(json.dumps({"error": str(failure)}, ensure_ascii=False))
        return 1
    print(json.dumps(result, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
