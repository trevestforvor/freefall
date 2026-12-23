# Freefall HandsFree development build

Use macOS 14 or later with Swift 6 Command Line Tools and Python 3.12 or
3.13 for the visual worker. From the final checkout directory, prepare the
Python environment once if it does not already exist.

```sh
uv venv --python 3.12 .venv
uv pip install --python .venv/bin/python -e .
```

Build the standalone Swift target with `sh scripts/build_handsfree.sh`.
For a debug build, use `FREEFALL_CONFIG=debug sh scripts/build_handsfree.sh`.

The script stages and verifies `app/build/Freefall HandsFree.app` using
an ad hoc signature. It leaves the stock app, installer and signing
keychain alone. It does not launch the app. The development bundle uses
the identifier `ai.freefall.handsfree.dev` and records the absolute checkout
path in `HandsFreeCheckout` to locate `.venv/bin/python`. Keep the checkout
and virtual environment in place. Rebuild after moving the checkout.

## Local configuration

Create `../HandsFree.local.json` one level above the checkout. Replace the
example URL and key file path with your own. Keep the key itself in a
separate file outside the checkout.

```json
{
  "base_url": "https://switchboard.example.invalid/v1",
  "key_file": "/absolute/path/to/switchboard.key"
}
```

Use `chmod 600 ../HandsFree.local.json` and apply the same permissions
to the key file. The prototype runs one Python worker from the checkout
and uses a synthetic screen. It never captures your desktop or posts
mouse clicks or keystrokes. Use a checkout you control.

The app uses the hardened runtime with only the microphone entitlement.
It runs outside the macOS App Sandbox. macOS may ask for permissions
again after each rebuild.

## Try the practice window

Start the existing local Phonon 2.5 English service on 127.0.0.1:9877.
Its health response must identify model `phonon-2` and profile
`five-value-25-en`. The Olares gateway needs an OpenAI-compatible
`/v1/chat/completions` route to Muse Glimmer 1.5 with vision and streaming
enabled under the `basalt-glimmer15-lowthink` alias. Configure that route
for local inference only. The client sends `x-smart-cloud: off`, rejects
redirects and has no fallback provider. The gateway controls final routing.

1. Run `open "app/build/Freefall HandsFree.app"`. The microphone starts off.
2. Click **Blue** or **Green** to check inference without speech. Try
   **Swap sides** and repeat. A dark outline marks the validated answer.
3. Click **Start listening** and grant microphone access if prompted.
   Say “Freefall, point to the green button.” Pause for about a second.
4. When Glimmer starts locating the button, say “Actually, the blue one.”
   The previous marker clears at speech onset. Only the corrected answer
   can appear once the old request has exited.
5. Say “Stop” to clear the task and keep listening. Press **Esc** with the
   window focused, click **Mute** or **Stop**, or close the window to end
   listening. The app also disarms on lock, sleep, and five minutes without
   an addressed request or correction.

Only the two colors are supported. Use the address phrase for a new task.
The app ignores unaddressed final transcripts apart from Stop and corrections
to an existing goal. Any new sustained sound can interrupt a pending answer.
Try a quiet room. If Phonon is unavailable, the microphone stays off or
the session ends. Button requests still work without the speech service.

## What runs where

- The Swift session uses Freefall's microphone and one bounded audio queue.
  A local adaptive energy detector uses 60 ms onset, 500 ms of pre-roll,
  800 ms of silence and a 30-second utterance limit. This is a first pass
  at the listening and interruption behavior in
  [LocalDive v0.2.5](https://github.com/EschatiaLabs/localdive/tree/v0.2.5).
  It is an independent implementation. Silero detection, partial transcripts,
  speech playback and unrestricted desktop tasks are future work.
- Phonon receives a complete 16 kHz mono WAV on loopback. This client keeps
  voice buffers and recognition results in memory. Only a color and the
  button layout pass to a per-request Python worker. No raw audio or
  verbatim transcript goes to Olares.
- The worker generates a practice image and two unlabeled element bounds,
  then sends those and a standardized Freefall Guide prompt to the configured
  endpoint. It accepts a single indexed `point #N` reply after stream completion.
  The worker and UI check the target independently. No action dispatcher runs.
- A new utterance invalidates the previous request immediately. One pending
  replacement waits for worker exit. After two seconds without an exit,
  the queued replacement is discarded. The gateway may still be generating
  the old response, which cannot update the marker.

## Checks

From the checkout, run the following with development dependencies installed
(`uv pip install --python .venv/bin/python -e '.[dev]'`).

```sh
sh app/scripts/test.sh --filter HandsFree
.venv/bin/python -m pytest tests/test_handsfree*.py
```

These optional checks call your services using generated data. The first
uses randomized positions and a balanced set of colors and sides. Its time
to command starts at the model request. It excludes app startup, speech
segmentation and transcription. The second checks speech and correction
through the production turn runner, with a disabled microphone.

```sh
FREEFALL_HANDSFREE_CONFIG="$PWD/../HandsFree.local.json" \
  .venv/bin/python scripts/check_handsfree.py --phonon --olares --elements --trials 20 --seed 8147

fixtures=$(mktemp -d)
say -o "$fixtures/green.aiff" "Freefall, point to the green button."
say -o "$fixtures/blue.aiff" "Actually, the blue one."
for color in green blue; do
  afconvert -f WAVE -d LEI16@16000 -c 1 "$fixtures/$color.aiff" "$fixtures/$color.wav"
done
FREEFALL_HANDSFREE_TEST_ROOT="$PWD" FREEFALL_HANDSFREE_TEST_WAV_DIR="$fixtures" \
  sh app/scripts/test.sh --filter HandsFree
```

The build leaves stock Freefall unchanged. Quit the practice window to return
to the original app. Moving the checkout requires rebuilding the development
bundle. Keep the scoped credential separate from version control.
