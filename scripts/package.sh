#!/bin/bash
# Builds dist/MacAssistant.app and a .dmg.
#
# RELEASE=1 builds what other people download: the engine (OMP) and a speech model travel inside the app, nothing points at
# this Mac, and dist/ also gets the .zip and checksum that install.sh uses.
#
# The app target is built by Xcode, because only an Xcode build extracts the App Intents metadata that Spotlight,
# Shortcuts and Siri read. So is the tool server inside it. Models are added after, then everything is signed.
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="MacAssistant"
VERSION="${VERSION:-0.2.1}"
RELEASE="${RELEASE:-}"
# The engine version this app is tested with. The checksums come from that release's SHA256SUMS.txt.
OMP_VERSION="19.6.0"
OMP_SHA256="7766357b8afc38f3954371b4f873aad4cab09b85c441713bada035c3ad37e453"
DIST="dist"
# APP_OUT: build somewhere else. scripts/self-update.py uses it to build beside the running app and swap afterwards.
APP="${APP_OUT:-$DIST/$APP_NAME.app}"

# Replacing the app under a running process breaks it. The updater builds aside, checks the signature, swaps and can go back.
if pgrep -f "^$(cd "$(dirname "$APP")" 2>/dev/null && pwd)/$APP_NAME.app/Contents/MacOS/$APP_NAME" >/dev/null; then
  echo "Mac Assistant is running from $APP. Use scripts/self-update.py start --reason \"...\" instead, or quit it first." >&2
  exit 1
fi

# Sign with a real identity so macOS remembers the permissions you grant across rebuilds. An ad-hoc signature
# ("-") makes every build look like a new app, and macOS asks for everything again, so it has to be asked for.
# Override with SIGN_IDENTITY="Developer ID Application: ..." or SIGN_IDENTITY=- for ad-hoc.
# A release is signed with Developer ID, the only certificate Apple notarizes. Builds for this Mac keep Apple Development, so
# the permissions already granted here stay.
identity() { security find-identity -v -p codesigning | grep "$1" | head -1 | sed -E 's/.*"(.*)"/\1/' || true; }
IDENTITY="${SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ] && [ -n "$RELEASE" ]; then
  IDENTITY="$(identity 'Developer ID Application')"
  [ -n "$IDENTITY" ] || { echo "A release needs a Developer ID Application certificate. Create it in Xcode > Settings > Accounts > Manage Certificates." >&2; exit 1; }
  # NOTARY_KEY: an App Store Connect API key file (.p8), with its NOTARY_KEY_ID and NOTARY_ISSUER.
  [ -f "${NOTARY_KEY:-}" ] && [ -n "${NOTARY_KEY_ID:-}" ] && [ -n "${NOTARY_ISSUER:-}" ] || { echo "Set NOTARY_KEY, NOTARY_KEY_ID and NOTARY_ISSUER to notarize the release." >&2; exit 1; }
fi
[ -n "$IDENTITY" ] || IDENTITY="$(identity 'Apple Development')"
[ -n "$IDENTITY" ] || IDENTITY="$(identity 'Developer ID Application')"
[ -n "$IDENTITY" ] || { echo "No signing certificate found. Add one in Xcode, or set SIGN_IDENTITY=- for a throwaway ad-hoc build." >&2; exit 1; }

command -v xcodegen >/dev/null || { echo "xcodegen is required: brew install xcodegen" >&2; exit 1; }
xcodegen generate --quiet

xcodebuild -project MacAssistant.xcodeproj -scheme MacAssistantApp -configuration Release \
  -derivedDataPath .build/xcode -destination 'platform=macOS,arch=arm64' \
  MARKETING_VERSION="$VERSION" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build > .build/xcodebuild.log 2>&1 \
  || { tail -30 .build/xcodebuild.log >&2; echo "xcodebuild failed, see .build/xcodebuild.log" >&2; exit 1; }

# Remove only our own outputs: Finder may have dist/ open and keeps recreating .DS_Store inside it.
mkdir -p "$DIST" "$(dirname "$APP")"
rm -rf "$APP"
[ -n "${APP_OUT:-}" ] || rm -f "$DIST"/*.dmg "$DIST"/*.zip "$DIST"/*.sha256
BUILT=".build/xcode/Build/Products/Release/$APP_NAME.app"
ditto "$BUILT" "$APP"
# xcodebuild registers its unsigned (ad-hoc) output with Launch Services, and URLs like macassistant:// then open that copy.
# An ad-hoc signature changes with every build, so macOS asks for every permission again. Keep only the signed copy known.
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREGISTER" -u "$PWD/$BUILT" >/dev/null 2>&1 || true
rm -rf "$BUILT"
cp .build/xcode/Build/Products/Release/assistant-mcp "$APP/Contents/MacOS/assistant-mcp"
# The updater ships with the app, so the copy that runs always belongs to a version that works.
cp scripts/self-update.py "$APP/Contents/Resources/self-update.py"
[ -n "$RELEASE" ] || printf '%s\n' "$PWD" > "$APP/Contents/Resources/source-repo.txt"
[ -d "$APP/Contents/Resources/Metadata.appintents" ] || { echo "App Intents metadata is missing from the build" >&2; exit 1; }

# Bundle Whisper models so the app works offline from the first launch.
# MODELS: space-separated WhisperKit variants. Use MODELS="" for a small app that downloads on demand.
# MODELS_SOURCE: a folder in the Hugging Face layout (default: where WhisperKit downloads them).
if [ -n "$RELEASE" ]; then MODELS="${MODELS-base}"; fi   # larger models download when chosen
MODELS="${MODELS-base large-v3-v20240930_turbo}"
MODELS_SOURCE="${MODELS_SOURCE:-$HOME/Documents/huggingface}"
REPO_PATH="models/argmaxinc/whisperkit-coreml"
# MODELS_FROM: the Models folder of an app already built. Cloned instead of copied, so it takes no extra disk space.
if [ -d "${MODELS_FROM:-}" ]; then cp -Rc "$MODELS_FROM" "$APP/Contents/Resources/Models"; MODELS=""; fi
for variant in $MODELS; do
  src="$MODELS_SOURCE/$REPO_PATH/openai_whisper-$variant"
  [ -d "$src" ] || { echo "Model not found: $src (open the app once with that model to download it)" >&2; exit 1; }
  dst="$APP/Contents/Resources/Models/$REPO_PATH"
  mkdir -p "$dst"
  ditto "$src" "$dst/openai_whisper-$variant"
  # Tokenizer matching the model family (large-v3-v2024..._turbo uses openai/whisper-large-v3).
  case "$variant" in
    large-v3*) tok="whisper-large-v3" ;;
    *) tok="whisper-$variant" ;;
  esac
  mkdir -p "$APP/Contents/Resources/Models/models/openai"
  ditto "$MODELS_SOURCE/models/openai/$tok" "$APP/Contents/Resources/Models/models/openai/$tok"
done

if [ -n "$RELEASE" ]; then
  omp=".build/omp-$OMP_VERSION"
  matches() { [ "$(shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1)" = "$OMP_SHA256" ]; }
  matches "$omp" || curl -fL --retry 3 -o "$omp" "https://github.com/can1357/oh-my-pi/releases/download/v$OMP_VERSION/omp-darwin-arm64"
  matches "$omp" || { echo "The engine does not match its checksum." >&2; exit 1; }
  mkdir -p "$APP/Contents/Helpers" "$APP/Contents/Resources/Licenses"
  cp -c "$omp" "$APP/Contents/Helpers/omp"; chmod 755 "$APP/Contents/Helpers/omp"
  curl -fsSL --retry 3 -o "$APP/Contents/Resources/Licenses/OMP.txt" "https://raw.githubusercontent.com/can1357/oh-my-pi/v$OMP_VERSION/LICENSE"
  for license in .build/checkouts/*/LICENSE*; do cp "$license" "$APP/Contents/Resources/Licenses/$(basename "$(dirname "$license")").txt"; done
  cp LICENSE "$APP/Contents/Resources/Licenses/MacAssistant.txt"
  # Nothing in a public download may carry this Mac's paths. Debug symbols do.
  strip -S "$APP/Contents/MacOS/$APP_NAME" "$APP/Contents/MacOS/assistant-mcp" 2>/dev/null
  if grep -rl "$HOME" "$APP/Contents" ; then echo "A file above contains a path from this Mac." >&2; exit 1; fi
fi

echo "Signing with: $IDENTITY"
# Inside out, one by one: --deep would also replace the engine's own signature.
# Notarization asks for the hardened runtime, which in turn needs the microphone and control of other apps declared.
STAMP=(); [ -z "$RELEASE" ] || STAMP=(--timestamp --options runtime --entitlements Resources/Release.entitlements)
sign() { codesign --force ${STAMP[@]+"${STAMP[@]}"} --sign "$IDENTITY" "$1"; }
for item in "$APP"/Contents/Frameworks/*; do [ ! -e "$item" ] || sign "$item"; done
sign "$APP/Contents/MacOS/assistant-mcp"
sign "$APP"
codesign --verify --deep --strict "$APP"

# Only one copy may answer macassistant:// links: the installed one, when there is one.
[ -n "${APP_OUT:-}" ] || [ -d "/Applications/$APP_NAME.app" ] || "$LSREGISTER" -f "$PWD/$APP" >/dev/null 2>&1 || true

if [ "${1:-}" = "--no-dmg" ]; then echo "Built $APP"; exit 0; fi
if [ -n "$RELEASE" ]; then
  archive() { rm -f "$DIST/$APP_NAME.zip"; ditto -c -k --norsrc --noextattr --noqtn --keepParent "$APP" "$DIST/$APP_NAME.zip"; }
  archive
  if [ -n "${NOTARY_KEY:-}" ]; then
    echo "Waiting for Apple to notarize…"
    xcrun notarytool submit "$DIST/$APP_NAME.zip" --key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER" --wait | tee .build/notary.log
    grep -q "status: Accepted" .build/notary.log || { echo "Apple did not accept it. See: xcrun notarytool log <id>" >&2; exit 1; }
    # The approval travels inside the app, so the first opening works offline too.
    xcrun stapler staple -q "$APP"
    spctl --assess --type execute "$APP"
    archive
  fi
  (cd "$DIST" && shasum -a 256 "$APP_NAME.zip" > "$APP_NAME.zip.sha256")
  echo "Built $APP and $DIST/$APP_NAME.zip"; exit 0
fi
hdiutil create -volname "$APP_NAME" -srcfolder "$APP" -ov -format UDZO "$DIST/$APP_NAME-$VERSION.dmg" >/dev/null
echo "Built $APP and $DIST/$APP_NAME-$VERSION.dmg"
