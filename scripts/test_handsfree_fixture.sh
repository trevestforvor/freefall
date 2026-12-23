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
case "${1:-guide}" in
  guide) FREEFALL_GUIDE_FIXTURE=1 sh app/scripts/test.sh --filter HandsFreeFixtureTests ;;
  actions) FREEFALL_ACTION_FIXTURE=1 sh app/scripts/test.sh --filter ActionFixtureTests ;;
  speech|sequences|goals)
    dir=$(mktemp -d)
    trap 'rm -f "$dir"/*.aiff "$dir"/*.wav; rmdir "$dir"' EXIT
    sample() {
      say -v Samantha -r 155 -o "$dir/$1.aiff" "$2"
      afconvert -f WAVE -d LEI16@16000 -c 1 "$dir/$1.aiff" "$dir/$1.wav"
    }
    sample stop "Stop."
    if [ "$1" = goals ]; then
      sample goal "Freefall, show me results for blue sky."
      sample correction "Actually, find green hills."
      FREEFALL_GOAL_WAV_DIR="$dir" FREEFALL_GOAL_FIXTURE=1 sh app/scripts/test.sh --filter spokenGlimmerGoals
    elif [ "$1" = sequences ]; then
      sample search "Freefall, search for blue sky."
      sample chain "Freefall, click the search field, then type: blue sky, then click the search button."
      sample correction "Actually, search for green hills."
      FREEFALL_SEQUENCE_WAV_DIR="$dir" FREEFALL_SEQUENCE_FIXTURE=1 sh app/scripts/test.sh --filter spokenSequencesStopAndCorrect
    else
      sample type "Freefall, type: blue sky."
      sample correction "Actually, type: green hills."
      sample click "Freefall, click the search button."
      sample longer "Freefall, type: meeting tomorrow at noon near the library and the coffee shop."
      FREEFALL_ACTION_WAV_DIR="$dir" FREEFALL_ACTION_FIXTURE=1 sh app/scripts/test.sh --filter ActionFixtureTests
    fi
    ;;
  *) echo "Usage: sh scripts/test_handsfree_fixture.sh [guide|actions|speech|sequences|goals]" >&2; exit 2 ;;
esac
