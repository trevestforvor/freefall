#!/bin/sh
# Package only the HandsFree SwiftPM product. No install, launch or keychain setup.
set -eu
cd "$(dirname "$0")/.."
root=$(pwd -P)
config=${FREEFALL_CONFIG:-release}
case "$config" in
  debug|release) ;;
  *) echo "FREEFALL_CONFIG must be debug or release" >&2; exit 2 ;;
esac

product=FreefallHandsFree
name="Freefall HandsFree"
identifier=ai.freefall.handsfree.dev
dest="$root/app/build/$name.app"
if [ -L "$dest" ] || { [ -e "$dest" ] &&
  [ "$(plutil -extract CFBundleIdentifier raw "$dest/Contents/Info.plist" 2>/dev/null || true)" != "$identifier" ]; }; then
  echo "Refusing to replace an unrelated app at $dest" >&2
  exit 1
fi

swift build --package-path app -c "$config" --product "$product"
bin=$(swift build --package-path app -c "$config" --show-bin-path)
mkdir -p "$root/app/build"
stage=$(mktemp -d "$root/app/build/.handsfree.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/$name.app"
plist="$app/Contents/Info.plist"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/$product" "$app/Contents/MacOS/$product"
cp app/Resources/AppIcon.icns "$app/Contents/Resources/"
cp app/Resources/Freefall-Info.plist "$plist"
plutil -replace CFBundleIdentifier -string "$identifier" "$plist"
plutil -replace CFBundleExecutable -string "$product" "$plist"
plutil -replace CFBundleName -string "$name" "$plist"
plutil -replace CFBundleDisplayName -string "$name" "$plist"
plutil -remove LSUIElement "$plist"
plutil -remove NSAppleEventsUsageDescription "$plist"
plutil -replace NSAccessibilityUsageDescription -string "$name uses Accessibility to mask sensitive fields and to click or type in your chosen window. Approve each action individually or enable hands-free steps for one session. Glimmer Goals can click, type, scroll and follow same-site links in supported apps and web pages without per-step approval." "$plist"
plutil -replace NSScreenCaptureUsageDescription -string "$name captures your selected window. Guide and visual requests send one image to Olares. Glimmer Goals sends a cropped window or masked browser page image, your goal, eligible controls and completed steps to Olares at each step." "$plist"
plutil -remove NSSpeechRecognitionUsageDescription "$plist"
plutil -replace NSMicrophoneUsageDescription -string "$name listens during active sessions, including Glimmer Goals. Speech recognition runs on this Mac." "$plist"
plutil -insert HandsFreeCheckout -string "$root" "$plist"
plutil -lint "$plist"

# Ad hoc only, even when the stock build's signing variables are set.
entitlements="$stage/HandsFree.entitlements"
plutil -create xml1 "$entitlements"
plutil -insert 'com\.apple\.security\.device\.audio-input' -bool true "$entitlements"
codesign --force --options runtime --timestamp=none --sign - \
  --entitlements "$entitlements" "$app"
codesign --verify --strict "$app"
if [ -e "$dest" ]; then mv "$dest" "$stage/previous.app"; fi
if ! mv "$app" "$dest"; then
  if [ -e "$stage/previous.app" ]; then mv "$stage/previous.app" "$dest"; fi
  exit 1
fi
printf 'Built %s\n' "$dest"
