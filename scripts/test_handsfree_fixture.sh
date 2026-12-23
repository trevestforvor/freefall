#!/bin/sh
# Opt-in. Opens and closes only a new copy of Freefall's own fixture.
set -eu
cd "$(dirname "$0")/.."
swift build --package-path app --product FixtureApp
bin=$(swift build --package-path app --show-bin-path)
app="app/build/HandsFreeFixture.app"
mkdir -p "$app/Contents/MacOS"
cp app/Resources/FixtureApp-Info.plist "$app/Contents/Info.plist"
cp "$bin/FixtureApp" "$app/Contents/MacOS/FixtureApp"
codesign --force --timestamp=none --sign - "$app"
FREEFALL_GUIDE_FIXTURE=1 sh app/scripts/test.sh --filter HandsFreeFixtureTests
