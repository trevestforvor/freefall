#!/bin/sh
# Opt in to spoken searches (default) or a multi-page trip (navigation).
# Each case gets a fresh, disposable Chrome profile.
# The test sends generated speech transcripts and fixture images to Olares.
set -eu
cd "$(dirname "$0")/.."
case "${1:-search}" in
  search)
    filter=spokenWebGoals
    navigation=0
    goal="Freefall, show me results for blue sky."
    correction="Actually, find green hills."
    ;;
  navigation)
    filter=spokenWebNavigation
    navigation=1
    goal="Freefall, scroll down and open mountain trails, then open the summit guide."
    correction="Actually, open mountain trails."
    ;;
  *) echo "Usage: $0 [search|navigation]" >&2; exit 2 ;;
esac

dir=$(mktemp -d)
server=
cleanup() {
  if [ -n "$server" ]; then
    kill "$server" 2>/dev/null || true
    wait "$server" 2>/dev/null || true
  fi
  rm -f "$dir"/*.aiff "$dir"/*.wav "$dir/url"
  rmdir "$dir"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
sample() {
  say -v Samantha -r 155 -o "$dir/$1.aiff" "$2"
  afconvert -f WAVE -d LEI16@16000 -c 1 "$dir/$1.aiff" "$dir/$1.wav"
}
sample goal "$goal"
sample stop "Stop."
sample correction "$correction"
python3 -I -u tests/fixtures/handsfree-web/serve.py > "$dir/url" &
server=$!
i=0
while [ ! -s "$dir/url" ]; do
  kill -0 "$server"
  i=$((i + 1))
  if [ "$i" -gt 100 ]; then echo "Fixture server unavailable" >&2; exit 1; fi
  sleep 0.1
done
FREEFALL_WEB_WAV_DIR="$dir" FREEFALL_WEB_FIXTURE_URL="$(cat "$dir/url")" \
  FREEFALL_WEB_FIXTURE="$((1 - navigation))" FREEFALL_WEB_NAVIGATION_FIXTURE="$navigation" \
  sh app/scripts/test.sh --filter "$filter"
