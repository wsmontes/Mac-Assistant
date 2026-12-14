#!/bin/bash
# Builds dist/MacAssistant.app and a .dmg.
#
# The app target is built by Xcode, because only an Xcode build extracts the App Intents metadata that Spotlight,
# Shortcuts and Siri read. The tool server comes from the Swift package. Models are added after, then everything is signed.
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="MacAssistant"
VERSION="${VERSION:-0.1.0}"
DIST="dist"
APP="$DIST/$APP_NAME.app"

command -v xcodegen >/dev/null || { echo "xcodegen is required: brew install xcodegen" >&2; exit 1; }
xcodegen generate --quiet

xcodebuild -project MacAssistant.xcodeproj -scheme MacAssistantApp -configuration Release \
  -derivedDataPath .build/xcode -destination 'platform=macOS,arch=arm64' \
  MARKETING_VERSION="$VERSION" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build > .build/xcodebuild.log 2>&1 \
  || { tail -30 .build/xcodebuild.log >&2; echo "xcodebuild failed, see .build/xcodebuild.log" >&2; exit 1; }

swift build -c release --arch arm64 --product assistant-mcp
BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"

# Remove only our own outputs: Finder may have dist/ open and keeps recreating .DS_Store inside it.
mkdir -p "$DIST"
rm -rf "$APP" "$DIST"/*.dmg
BUILT=".build/xcode/Build/Products/Release/$APP_NAME.app"
ditto "$BUILT" "$APP"
# xcodebuild registers its unsigned (ad-hoc) output with Launch Services, and URLs like macassistant:// then open that copy.
# An ad-hoc signature changes with every build, so macOS asks for every permission again. Keep only the signed copy known.
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREGISTER" -u "$PWD/$BUILT" >/dev/null 2>&1 || true
rm -rf "$BUILT"
cp "$BIN_DIR/assistant-mcp" "$APP/Contents/MacOS/assistant-mcp"
[ -d "$APP/Contents/Resources/Metadata.appintents" ] || { echo "App Intents metadata is missing from the build" >&2; exit 1; }

# Bundle Whisper models so the app works offline from the first launch.
# MODELS: space-separated WhisperKit variants. Use MODELS="" for a small app that downloads on demand.
# MODELS_SOURCE: a folder in the Hugging Face layout (default: where WhisperKit downloads them).
MODELS="${MODELS-base large-v3-v20240930_turbo}"
MODELS_SOURCE="${MODELS_SOURCE:-$HOME/Documents/huggingface}"
REPO_PATH="models/argmaxinc/whisperkit-coreml"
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

# Sign with a real identity so macOS remembers the permissions you grant across rebuilds. An ad-hoc signature
# ("-") makes every build look like a new app, and macOS asks for everything again.
# Override with SIGN_IDENTITY="Developer ID Application: ..." or SIGN_IDENTITY=- for ad-hoc.
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | grep -E 'Apple Development|Developer ID Application' | head -1 | sed -E 's/.*"(.*)"/\1/')}"
[ -n "$IDENTITY" ] || IDENTITY="-"
echo "Signing with: $IDENTITY"
codesign --force --deep --sign "$IDENTITY" "$APP"

"$LSREGISTER" -f "$PWD/$APP" >/dev/null 2>&1 || true

if [ "${1:-}" = "--no-dmg" ]; then echo "Built $APP"; exit 0; fi
hdiutil create -volname "$APP_NAME" -srcfolder "$APP" -ov -format UDZO "$DIST/$APP_NAME-$VERSION.dmg" >/dev/null
echo "Built $APP and $DIST/$APP_NAME-$VERSION.dmg"
