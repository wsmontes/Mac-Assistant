#!/bin/bash
# Installs or updates Mac Assistant:
#   curl -fsSL https://raw.githubusercontent.com/wsmontes/Mac-Assistant/main/install.sh | bash
#
# Downloads the latest release, checks it, puts it in Applications and opens it. The app asks for a DeepSeek key and sets up
# the rest. Settings, memory and permissions are kept when updating. Nothing here needs an administrator password.
set -euo pipefail

main() {
  local base="${MA_DOWNLOAD:-https://github.com/wsmontes/Mac-Assistant/releases/latest/download}"
  local team="955573A4YH" name="MacAssistant"
  local folder="${MA_FOLDER:-/Applications}"
  fail() { echo "Mac Assistant was not installed: $1" >&2; exit 1; }

  [ "$(uname -s)" = Darwin ] || fail "it only runs on a Mac."
  [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ] || fail "it needs a Mac with Apple Silicon (M1 or later)."
  [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 15 ] || fail "it needs macOS 15 or later. Update in System Settings > General > Software Update."
  if [ -z "${MA_FOLDER:-}" ] && [ ! -w "$folder" ]; then folder="$HOME/Applications"; fi
  mkdir -p "$folder"
  [ "$(df -g "$folder" | awk 'NR==2 {print $4}')" -ge 2 ] || fail "it needs 2 GB of free disk space."

  local app="$folder/$name.app"
  local source="$app/Contents/Resources/source-repo.txt"
  if [ -f "$source" ] && [ -d "$(cat "$source")" ] && [ -z "${MA_FORCE:-}" ]; then
    fail "this copy was built from source in $(cat "$source") and updates itself from there. Set MA_FORCE=1 to replace it."
  fi

  # Beside the destination, so the final move is instant and can be undone.
  work="$(mktemp -d "$folder/.mac-assistant-install.XXXXXX")"
  trap 'rm -rf "$work"' EXIT

  echo "Downloading Mac Assistant…"
  curl -fL --retry 3 --progress-bar -o "$work/$name.zip" "$base/$name.zip" || fail "the download did not finish. Check the internet connection and try again."
  curl -fsSL --retry 3 -o "$work/$name.zip.sha256" "$base/$name.zip.sha256" || fail "the checksum could not be downloaded."
  (cd "$work" && shasum -a 256 -c "$name.zip.sha256" >/dev/null 2>&1) || fail "the download is damaged. Try again."
  ditto -x -k "$work/$name.zip" "$work/new"
  codesign --verify --deep --strict -R="anchor apple generic and certificate leaf[subject.OU] = \"$team\"" "$work/new/$name.app" 2>/dev/null \
    || fail "the app is not signed by its author."

  if pgrep -f "^$app/Contents/MacOS/$name" >/dev/null; then
    echo "Closing the running copy…"
    pkill -TERM -f "^$app/Contents/MacOS/$name" || true
    for _ in $(seq 20); do pgrep -f "^$app/Contents/MacOS/$name" >/dev/null || break; sleep 0.5; done
    ! pgrep -f "^$app/Contents/MacOS/$name" >/dev/null || fail "the running copy did not close. Quit it and try again."
  fi
  [ ! -e "$app" ] || mv "$app" "$work/old.app"
  mv "$work/new/$name.app" "$app" || { [ ! -e "$work/old.app" ] || mv "$work/old.app" "$app"; fail "it could not be copied to $folder."; }

  echo "Installed in $folder."
  [ -n "${MA_NO_OPEN:-}" ] || { open "$app"; echo "Mac Assistant is open. Paste your DeepSeek key in its window and it does the rest."; }
}

main "$@"
