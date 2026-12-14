#!/bin/bash
# Builds a release MacAssistant.app and a .dmg in dist/. Ad-hoc signed, for local testing.
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="MacAssistant"
VERSION="${VERSION:-0.1.0}"
DIST="dist"
APP="$DIST/$APP_NAME.app"

swift build -c release --arch arm64
BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"

# Remove only our own outputs: Finder may have dist/ open and keeps recreating .DS_Store inside it.
rm -rf "$APP" "$DIST"/*.dmg
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
cp "$BIN_DIR/assistant-mcp" "$APP/Contents/MacOS/assistant-mcp"

cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# SwiftPM resource bundles from dependencies must sit next to the app resources.
for b in "$BIN_DIR"/*.bundle; do
  [ -e "$b" ] && cp -R "$b" "$APP/Contents/Resources/"
done

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>Mac Assistant</string>
  <key>CFBundleIdentifier</key><string>com.wsmontes.mac-assistant</string>
  <key>CFBundleExecutable</key><string>$APP_NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSScreenCaptureUsageDescription</key><string>Mac Assistant can show a small live view of another app's window while the assistant operates it, so you can watch it work.</string>
  <key>NSServices</key>
  <array>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>Ask Mac Assistant</string></dict>
      <key>NSMessage</key><string>askSelection</string>
      <key>NSPortName</key><string>MacAssistant</string>
      <key>NSSendTypes</key><array><string>NSStringPboardType</string></array>
    </dict>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>Send to Mac Assistant</string></dict>
      <key>NSMessage</key><string>sendFiles</string>
      <key>NSPortName</key><string>MacAssistant</string>
      <key>NSSendTypes</key><array><string>public.file-url</string></array>
    </dict>
  </array>
  <key>NSDocumentsFolderUsageDescription</key><string>Mac Assistant can read and organize files in your Documents folder when you ask it to.</string>
  <key>NSDesktopFolderUsageDescription</key><string>Mac Assistant can read and organize files on your Desktop when you ask it to.</string>
  <key>NSDownloadsFolderUsageDescription</key><string>Mac Assistant can read and organize files in your Downloads folder when you ask it to.</string>
  <key>NSMicrophoneUsageDescription</key><string>Mac Assistant listens for your wake phrase and transcribes what you say on this Mac.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Mac Assistant uses Apple's on-device speech recognition for voice commands.</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>NSHumanReadableCopyright</key><string>Copyright © $(date +%Y) Wagner Montes. MIT License.</string>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>com.wsmontes.mac-assistant</string>
      <key>CFBundleURLSchemes</key><array><string>macassistant</string></array>
    </dict>
  </array>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Audio or Video</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array><string>public.audio</string><string>public.movie</string></array>
    </dict>
  </array>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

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

hdiutil create -volname "$APP_NAME" -srcfolder "$APP" -ov -format UDZO "$DIST/$APP_NAME-$VERSION.dmg" >/dev/null
echo "Built $APP and $DIST/$APP_NAME-$VERSION.dmg"
