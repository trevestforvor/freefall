# Freefall HandsFree for macOS

**Desktop Guide** points to a control in the front window of an app you choose
and displays short answers in Freefall's overlay. **Practice** uses a generated
picture with two colored buttons. Both modes start with the microphone off.
The companion has no click, typing, clipboard or app-launch command.

## Try Desktop Guide

1. Open a harmless document in an app such as TextEdit. Keep it on the same
   desktop as HandsFree. Open **Freefall HandsFree** and choose **Desktop Guide**.
2. Use **Allow…** for Screen Recording and Accessibility. macOS manages these
   permissions under **System Settings › Privacy & Security**. If prompted,
   quit and reopen this copy of HandsFree. Press **Refresh** after any changes.
3. Select the app under **Shared app**. Start with a window whose entire
   contents you are comfortable sharing with your Olares. Click **Start Guide**
   and approve microphone access. Bring the chosen app forward within 30 seconds.
   Look for the **Guide · Mic on** indicator.
4. Say “Freefall, where is the Share button?” or “Freefall, what does this
   window show?” Pause briefly. The companion points without moving your
   mouse and shows any answer in a bubble. It stays available while listening.
5. To interrupt or revise the last question, say “Actually, where is Print?”
   within 30 seconds. Use “Freefall” again for a new question.
6. Say “Stop” to clear a question while keeping the mic on. **Click the stop
   square on the overlay or switch back to HandsFree to end listening.**
   Mute, Stop, or Escape while the HandsFree window is focused also end the
   session. Switching away from the selected app, locking the Mac, sleep,
   closing the window or five minutes of inactivity disarms listening.

If the app you want is missing, make one of its windows visible on the current
desktop and press **Refresh**. Password managers and HandsFree are excluded.
If a window is moved, replaced, hidden or no longer in front, the result may
be discarded. Ask again with the intended window in front. Another screen,
a menu, a popover or a second document can fall outside the captured region.
The model can misread or misplace controls, especially after scrolling.

## What is shared

- The microphone feeds a bounded queue. While waiting for the selected app to
  come forward, audio is dropped. During listening, a local Silero worker
  classifies 32 ms frames. Only completed utterances go to the Phonon service
  on this Mac. The address check runs **after** local transcription. Anyone
  within earshot can interrupt or say the address phrase.
- For each accepted Desktop Guide question, the Mac requests **one image**
  of the chosen process's front normal window on one display, using
  ScreenCaptureKit. It sends the cropped JPEG, question and Guide prompt
  to the configured Olares endpoint. A correction includes the previous
  question. The previous image is never included. No audio, raw Accessibility
  tree, app list or continuous screen stream goes to the model.
- Freefall checks process identity, window ID, position and permissions.
  Password-manager windows and recognized protected fields are masked.
  A failed focus or privacy check can block capture. Masking is best effort
  for custom controls and unfocused fields. **Visible documents, account
  details, secrets in ordinary text and other window content may be readable.**
  Keep sensitive material out of the selected window.
- The companion uses in-memory buffers and private subprocess pipes. It does
  not save screenshots, audio or conversation history. The separate Phonon
  service, gateway and model host control their own retention. Verify your
  routing and logging settings before using private content.
- New speech immediately cancels the active turn once Silero detects onset.
  Results from an invalidated request cannot update the overlay. A replacement
  waits for the preceding child to exit. Cancellation cannot retract an
  already transmitted request.

## Build and configuration

Use macOS 14 or later, Swift 6 Command Line Tools, uv and Python 3.12 or 3.13.
Run from the fork on the `feature/phonon-olares` branch. Create the environment
once, then install the worker and the pinned speech runtime.

```sh
uv venv --python 3.12 .venv
uv pip install --python .venv/bin/python -e . numpy==2.5.5 onnxruntime==1.23.2
uv pip install --python .venv/bin/python --no-deps silero-vad==6.2.1
sh scripts/build_handsfree.sh
```

The worker uses only the verified ONNX graph in the
[Silero VAD 6.2.1 package](https://pypi.org/project/silero-vad/6.2.1/).
The no-dependencies install deliberately skips the unused PyTorch wrapper
dependencies. A generic dependency check may report these as missing.
The worker verifies the graph hash and runs a silence check every time it
starts. Missing dependencies or a stalled detector stop listening.

The build produces `app/build/Freefall HandsFree.app` with the identifier
`ai.freefall.handsfree.dev`. It uses an ad hoc signature and the hardened
runtime with a microphone entitlement, outside the App Sandbox. macOS can
require permissions again after rebuilding. It depends on the absolute
checkout path recorded in `HandsFreeCheckout` and its editable `.venv`.
Keep the checkout mounted and trusted. Rebuild after moving it. The regular
Freefall app and installer are unchanged.

Start the existing Phonon 2.5 English service at `127.0.0.1:9877`. Its health
response must identify model `phonon-2` and profile `five-value-25-en`.
Configure a local-only OpenAI-compatible Olares vision and streaming route
at `/v1/chat/completions` under the Muse Glimmer 1.5 alias
`basalt-glimmer15-lowthink`. The client sends `x-smart-cloud: off`, rejects
redirects and does not select alternate providers. The gateway controls routing.

Keep `../HandsFree.local.json` one level above the checkout. Use an existing
scoped device credential in a separate file. Both files must be regular
owner-only files (`chmod 600`). Substitute the appropriate URL and key path.

```json
{
  "base_url": "https://switchboard.example.invalid/v1",
  "key_file": "/absolute/path/to/switchboard.key"
}
```

Launch with `open "app/build/Freefall HandsFree.app"`. Practice needs no
screen permissions. Click either color to check inference with the mic off.
Use **Start listening**, say “Freefall, point to the green button,” then
“Actually, the blue one.” Practice sends a standardized color request and
a generated image with two unlabeled element bounds.

## Integration and verification

The detector retains 500 ms of pre-roll, requires two positive 32 ms frames
for onset and 800 ms of quiet to finish. It rejects utterances longer than
30 seconds. It uses the [Silero ONNX state contract](https://github.com/snakers4/silero-vad/blob/v6.2.1/src/silero_vad/utils_vad.py)
with a continuous 24-to-16 kHz resampler. This is an independent implementation
of the listening and interrupt behavior inspired by
[LocalDive](https://github.com/EschatiaLabs/localdive/tree/v0.2.5).
Phonon receives a completed WAV. There are no partial transcripts or voice replies.

The desktop worker uses Freefall's Guide prompt, streaming provider, command
parser and safety gate. It accepts at most one pixel point and one short
answer after the full stream passes validation. A local `ClientSession` in
`.guide` mode runs the Guide executor, coordinate mapping, companion flight
and answer bubble. It does not start a second WebSocket session, input tap or
continuous capture. Practice keeps the existing indexed-element test.

Run the offline suites after installing the development dependencies.

```sh
uv pip install --python .venv/bin/python -e '.[dev]'
sh app/scripts/test.sh --filter HandsFree
.venv/bin/python -m pytest tests/test_handsfree*.py
```

An optional **local desktop test** briefly activates the bundled FixtureApp
in its own process and checks one window capture and Guide overlay. It requires
Screen Recording and Accessibility for the test runner. It does not use the
microphone or network and does not save a screenshot.

```sh
sh scripts/test_handsfree_fixture.sh
```

The following optional tests call the configured services on generated data.
The first measures model time for Practice. The second exercises both modes
with synthetic voice and images, including a correction. No real microphone
or desktop capture is used for these service tests.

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
